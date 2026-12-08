# frozen_string_literal: true

require 'json'
require 'rack/mock'
require 'opentelemetry/sdk'
require 'beacon/security'

run = ENV.fetch('BEACON_VALIDATION_RUN')
resource = OpenTelemetry::SDK::Resources::Resource.create('service.name' => run, 'service.version' => 'validation-application', 'validation.run' => run)
traces = OpenTelemetry::SDK::Trace::TracerProvider.new(resource: resource)
exporter = OpenTelemetry::SDK::Trace::Export::InMemorySpanExporter.new
traces.add_span_processor(OpenTelemetry::SDK::Trace::Export::SimpleSpanProcessor.new(exporter))
if ENV['BEACON_VALIDATION_TRACE_ENDPOINT']
  require 'opentelemetry-exporter-otlp'
  remote = OpenTelemetry::Exporter::OTLP::Exporter.new(endpoint: ENV.fetch('BEACON_VALIDATION_TRACE_ENDPOINT'))
  traces.add_span_processor(OpenTelemetry::SDK::Trace::Export::SimpleSpanProcessor.new(remote))
end
tracer = traces.tracer('security-wire-validation')
retained = []
diagnostics = Object.new
diagnostics.define_singleton_method(:write) { |event| retained << event }
runtime = Beacon::Security.start(resource: resource, diagnostics: diagnostics)
app = Beacon::Security::Middleware.new(lambda { |env|
  env['beacon.security.route'] = '/wire-validation'
  tracer.in_span('file-child') { File.read(File::NULL) }
  [200, {}, []]
}, runtime: runtime)
tracer.in_span('rack-parent', kind: :server) { app.call(Rack::MockRequest.env_for('/?path=%2Fdev%2Fnull')) }
runtime.collect_inventory
accepted = runtime.force_flush(timeout: 10)
output = { run: run, ruby: RUBY_DESCRIPTION, gem: Gem.loaded_specs.fetch('beacon-security').full_gem_path, spec: Beacon::Security::SPEC_COMMIT,
           accepted: accepted, instance_id: runtime.instance_id, events: retained,
           spans: exporter.finished_spans.map { |span| { name: span.name, trace_id: span.hex_trace_id, span_id: span.hex_span_id, parent_span_id: span.parent_span_id.unpack1('H*') } },
           stats: runtime.stats.snapshot.to_h { |(signal, result), count| ["#{signal}.#{result}", count] } }
puts JSON.pretty_generate(output)
runtime.shutdown
traces.shutdown
abort 'Security delivery failed' unless accepted
