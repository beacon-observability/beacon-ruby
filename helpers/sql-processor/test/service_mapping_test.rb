# frozen_string_literal: true

# Copyright The OpenTelemetry Authors
#
# SPDX-License-Identifier: Apache-2.0

require 'test_helper'
require 'json'
require 'open3'

describe OpenTelemetry::Helpers::SqlProcessor::ServiceMapping do
  mapping = OpenTelemetry::Helpers::SqlProcessor::ServiceMapping
  processor = OpenTelemetry::Helpers::SqlProcessor::ServiceMappingProcessor
  # beacon-spec@60a7141df8b00731bedee493f7daf7fb2c29b5e1
  vectors = JSON.parse(File.read(File.join(__dir__, 'fixtures/trace-db-service-mapping.json')))
  let(:provider) { OpenTelemetry::SDK::Trace::TracerProvider.new }
  let(:exporter) { OpenTelemetry::SDK::Trace::Export::InMemorySpanExporter.new }
  let(:output) { StringIO.new }

  before { provider.add_span_processor(OpenTelemetry::SDK::Trace::Export::SimpleSpanProcessor.new(exporter)) }
  after { provider.shutdown }

  vectors.fetch('cases').each do |test|
    it test.fetch('name') do
      rules = mapping.new(test.fetch('config'), logger: Logger.new(output))
      provider.add_span_processor(processor.new(rules))
      scope = test.fetch('supported') ? 'OpenTelemetry::Instrumentation::PG' : 'OpenTelemetry::Instrumentation::PGExtra'
      attrs = test.fetch('attributes')
      provider.tracer(scope).in_span('query', attributes: attrs.dup, kind: test.fetch('span_kind').downcase.to_sym) {}
      _(exporter.finished_spans.fetch(0).attributes || {}).must_equal attrs.merge(test.fetch('expected').fetch('attributes'))
      _(output.string).must_be_empty if test['config'].to_s.strip.empty?
    end
  end

  it 'normalizes both sides of every system replacement' do
    _(mapping::SYSTEM_ALIASES).must_equal vectors.fetch('system_aliases')
    vectors.fetch('system_aliases').each do |legacy, stable|
      rules = mapping.new(" \v#{legacy.upcase}\r=Orders DB,#{stable}=Orders DB")
      [legacy, stable].each do |system|
        _(rules[mapping.system_name('db.system' => " \f#{system.upcase}\t")]).must_equal 'Orders DB'
      end
    end
  end

  it 'warns once without disclosing malformed rules, conflicts or valid values' do
    config = "bad,broken=\xff,1private=name,pG=a,pg=b,pg=a,evil=x\x7f,K=k,redis=Cache"
    rules = mapping.new(config, logger: Logger.new(output))
    _(rules[mapping.system_name('db.system' => 'pg')]).must_be_nil
    _(rules[mapping.system_name('db.system' => 'evil')]).must_be_nil
    _(rules[mapping.system_name('db.system' => 'k')]).must_be_nil
    _(rules[mapping.system_name('db.system' => 'redis')]).must_equal 'Cache'
    _(output.string.lines.size).must_equal 1
    _(output.string.split('-- : ').last).must_equal "Ignoring invalid or conflicting BEACON_SERVICE_MAPPING entries\n"
  end

  it 'reads final attributes on supported clients, including late connection metadata' do
    provider.add_span_processor(processor.new(mapping.new('postgres=Orders,redis=Cache')))
    %w[PG Mysql2 Trilogy Redis Mongo Dalli LMDB].each do |scope|
      tracer = provider.tracer("OpenTelemetry::Instrumentation::#{scope}")
      tracer.in_span('connect', kind: :client) do |span|
        span.add_attributes('db.system' => 'postgres', 'db.system.alias' => 'manual')
        span.set_attribute('db.system.name', 'redis')
      end
      _(exporter.finished_spans.last.attributes['db.system.alias']).must_equal 'Cache'
      tracer.in_span('query', kind: :client, attributes: { 'db.system' => 'postgres' }) { |s| s['db.system.name'] = 'unknown' }
      _(exporter.finished_spans.last.attributes).wont_include 'db.system.alias'
    end
  end

  it 'requires an exact DynamoDB scope, handler, service and normalized database system' do
    provider.add_span_processor(processor.new(mapping.new('aws.dynamodb=Orders,redis=Cache')))
    scopes = { 'OpenTelemetry::Instrumentation::AwsSdk' => 'Aws::Plugins::AwsSdk', 'aws.dynamodb.client' => 'Aws::Plugins::Telemetry' }
    scopes.each do |scope, handler|
      attrs = { 'rpc.system' => 'aws-api', 'rpc.service' => 'DynamoDB', 'code.namespace' => handler, 'db.system' => ' DynamoDB ' }
      tracer = provider.tracer(scope)
      tracer.in_span('ListTables', kind: :client, attributes: attrs.dup) {}
      _(exporter.finished_spans.last.attributes).must_equal attrs.merge('db.system.alias' => 'Orders')

      [
        attrs.merge('rpc.service' => 'S3'),
        attrs.except('rpc.service'),
        attrs.merge('rpc.system' => 'other'),
        attrs.merge('code.namespace' => 'custom'),
        attrs.merge('db.system.name' => 'redis'),
        attrs.except('db.system')
      ].each do |other|
        tracer.in_span('ListTables', kind: :client, attributes: other.dup) {}
        _(exporter.finished_spans.last.attributes).must_equal other
      end
      tracer.in_span('ListTables', kind: :internal, attributes: attrs.dup) {}
      _(exporter.finished_spans.last.attributes).must_equal attrs
      provider.tracer("#{scope}.custom").in_span('ListTables', kind: :client, attributes: attrs.dup) {}
      _(exporter.finished_spans.last.attributes).must_equal attrs
      tracer.in_span('ListTables', kind: :client, attributes: attrs.dup) { |span| span['rpc.service'] = 'S3' }
      _(exporter.finished_spans.last.attributes).wont_include 'db.system.alias'
    end
  end

  it 'retains the environment-selected exporter and sampler' do
    script = <<~RUBY
      require 'opentelemetry/sdk'
      require 'opentelemetry-helpers-sql-processor'
      OpenTelemetry::SDK.configure
      OpenTelemetry::Helpers::SqlProcessor::ServiceMapping.install
      tracer = OpenTelemetry.tracer_provider.tracer('OpenTelemetry::Instrumentation::Redis')
      tracer.in_span('PING', kind: :client, attributes: { 'db.system' => 'redis' }) {}
      OpenTelemetry.tracer_provider.force_flush
    RUBY
    env = { 'OTEL_TRACES_EXPORTER' => 'console', 'BEACON_SERVICE_MAPPING' => 'redis=OrdersCache' }
    %w[always_on always_off].each do |sampler|
      output, error, status = Open3.capture3(env.merge('OTEL_TRACES_SAMPLER' => sampler), RbConfig.ruby, '-e', script)
      _(status.success?).must_equal true, error
      _(output.include?('OrdersCache')).must_equal(sampler == 'always_on')
    end
  end

  it 'resolves the original MySQL span system even when DBM identifies MariaDB' do
    config = OpenTelemetry::Helpers::SqlProcessor::DBM.new({ 'BEACON_DBM_PROPAGATION_MODE' => 'service',
                                                             'BEACON_SERVICE_MAPPING' => 'mysql=My DB,mariadb=Other' })
    client = Struct.new(:server_info).new({ version: 'MariaDB' })
    sql = config.inject_mysql(client, 'SELECT 1', { 'db.system' => 'mysql', 'db.system.alias' => 'manual' })
    _(sql).must_include "db.system.alias='My%20DB',db.system.name='mariadb'"
  end
end
