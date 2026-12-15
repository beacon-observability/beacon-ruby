# frozen_string_literal: true

require 'bundler/setup'
require 'rack/mock'
require 'rack/request'
require 'opentelemetry/sdk'
require 'beacon/security'

ENV['OTEL_TRACES_EXPORTER'] ||= 'none'
ENV['OTEL_METRICS_EXPORTER'] ||= 'none'
ENV['OTEL_LOGS_EXPORTER'] ||= 'none'
OpenTelemetry::SDK.configure do |config|
  config.service_name = ENV.fetch('OTEL_SERVICE_NAME', 'beacon-ruby-security-example')
end
runtime = Beacon::Security.start
tracer = OpenTelemetry.tracer_provider.tracer('beacon-security-example')
app = Beacon::Security::Middleware.new(lambda { |env|
  path = Rack::Request.new(env).params.fetch('path')
  File.read(path)
  [200, {}, []]
}, runtime: runtime)
tracer.in_span('example-request', kind: :server) do
  app.call(Rack::MockRequest.env_for('/?path=%2Fdev%2Fnull'))
end
runtime.collect_inventory
runtime.force_flush(timeout: 5)
runtime.shutdown
OpenTelemetry.tracer_provider.shutdown
