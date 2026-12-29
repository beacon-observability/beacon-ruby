# frozen_string_literal: true

# Copyright The OpenTelemetry Authors
#
# SPDX-License-Identifier: Apache-2.0

require 'minitest/autorun'
require 'opentelemetry/sdk'
require 'opentelemetry-instrumentation-aws_sdk'
require 'opentelemetry-helpers-sql-processor'

if ENV.fetch('TEST_AWS_SDK') == 'v2'
  require 'aws-sdk'
else
  require 'aws-sdk-dynamodb'
  require 'aws-sdk-s3'
end

ENV['BEACON_SERVICE_MAPPING'] = 'dynamodb=Orders,s3=Storage'
exporter = OpenTelemetry::SDK::Trace::Export::InMemorySpanExporter.new
OpenTelemetry::SDK.configure do |config|
  config.add_span_processor(OpenTelemetry::SDK::Trace::Export::SimpleSpanProcessor.new(exporter))
  config.use('OpenTelemetry::Instrumentation::AwsSdk')
end
OpenTelemetry::Helpers::SqlProcessor::ServiceMapping.install

describe 'AWS database service mapping' do
  telemetry = ENV.fetch('TEST_AWS_SDK') == 'telemetry'
  options = { stub_responses: true, region: 'us-east-1', credentials: Aws::Credentials.new('test', 'test') }
  options[:telemetry_provider] = Aws::Telemetry::OTelProvider.new if telemetry
  before { exporter.reset }

  it 'exports only the DynamoDB client alias and preserves the original system attributes' do
    Aws::DynamoDB::Client.new(options).list_tables
    span = exporter.finished_spans.find { |item| item.name == 'DynamoDB.ListTables' }
    _(span.kind).must_equal :client
    _(span.instrumentation_scope.name).must_equal(telemetry ? 'aws.dynamodb.client' : 'OpenTelemetry::Instrumentation::AwsSdk')
    _(span.instrumentation_scope.version).must_equal(telemetry ? '' : '0.13.0')
    _(span.attributes['rpc.system']).must_equal 'aws-api'
    _(span.attributes['rpc.service']).must_equal 'DynamoDB'
    _(span.attributes['code.namespace']).must_equal(telemetry ? 'Aws::Plugins::Telemetry' : 'Aws::Plugins::AwsSdk')
    systems = case ENV.fetch('OTEL_SEMCONV_STABILITY_OPT_IN')
              when 'database' then { 'db.system.name' => 'aws.dynamodb' }
              when 'database/dup' then { 'db.system' => 'dynamodb', 'db.system.name' => 'aws.dynamodb' }
              else { 'db.system' => 'dynamodb' }
              end
    _(span.attributes.slice('db.system', 'db.system.name')).must_equal systems
    _(span.attributes['db.system.alias']).must_equal 'Orders'
    _(exporter.finished_spans.count { |item| item.attributes&.key?('db.system.alias') }).must_equal 1
  end

  it 'leaves S3 alone even on the shared legacy scope' do
    Aws::S3::Client.new(options).list_buckets
    span = exporter.finished_spans.find { |item| item.name == 'S3.ListBuckets' }
    _(span.kind).must_equal :client
    _(span.instrumentation_scope.name).must_equal(telemetry ? 'aws.s3.client' : 'OpenTelemetry::Instrumentation::AwsSdk')
    _(span.attributes['rpc.service']).must_equal 'S3'
    _(span.attributes).wont_include 'db.system.alias'
  end
end
