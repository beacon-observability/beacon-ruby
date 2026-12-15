# frozen_string_literal: true

require 'json'
require 'rack/mock'
require 'opentelemetry/sdk'
require 'beacon/security'
require_relative 'http_peer'

abort 'Expected an installed gem' if ENV['BEACON_TEST_INSTALLED'] == 'true' && $LOADED_FEATURES.any?(File.expand_path('../lib/beacon/security.rb', __dir__))
abort 'Logs SDK/exporter must be absent' if Gem::Specification.any? { |spec| spec.name.match?(/opentelemetry-(?:logs|exporter-otlp-logs)/) }
resource = OpenTelemetry::SDK::Resources::Resource.create('service.name' => 'installed-security-smoke', 'service.version' => 'application-version')
traces = OpenTelemetry::SDK::Trace::TracerProvider.new(resource: resource)
tracer = traces.tracer('package-smoke')
peer = HTTPPeer.new
configuration = Beacon::Security::Configuration.new('BEACON_SECURITY_ENABLED' => 'true', 'BEACON_SECURITY_EXPORTER_MODE' => 'http',
                                                    'BEACON_SECURITY_EXPORTER_ENDPOINT' => "http://127.0.0.1:#{peer.port}")
runtime = Beacon::Security.start(configuration: configuration, resource: resource)
app = Beacon::Security::Middleware.new(lambda { |_env|
  File.read(File::NULL)
  [200, {}, []]
}, runtime: runtime)
tracer.in_span('installed-request', kind: :server) { app.call(Rack::MockRequest.env_for('/?path=%2Fdev%2Fnull')) }
runtime.collect_inventory
abort 'Receiver did not accept all events' unless runtime.force_flush(timeout: 5)
abort 'Expected a correlated finding' unless peer.receiver.findings.values.any? { |event| event.trace && event.rule == 'path_traversal' }
abort 'Expected an activated gem inventory' unless peer.receiver.inventory[:dependencies].any? { |dependency| dependency.name == 'beacon-security' }
abort 'Unexpected Logs or grpc native loading in HTTP mode' if $LOADED_FEATURES.any? { |path| path.match?(%r{opentelemetry/(?:sdk/logs|exporter/otlp/logs)|grpc_c}) }
require 'pg'
require 'mysql2'
Beacon::Security::Hooks.install
postgres = PG.connect(host: '127.0.0.1', port: ENV.fetch('BEACON_TEST_PG_PORT'), user: 'postgres', password: 'beacon-local-test')
mysql = Mysql2::Client.new(host: '127.0.0.1', port: ENV.fetch('BEACON_TEST_MYSQL_PORT').to_i, username: 'root', password: 'beacon-local-test', database: 'security_test')
[postgres, mysql].each do |database|
  request = Beacon::Security::Middleware.new(lambda { |_env|
    if database.equal?(postgres)
      database.exec_params('SELECT $1::text', ['package-private'])
      database.exec("SELECT 'package-private'")
    else
      statement = database.prepare('SELECT ?')
      statement.execute('package-private')
      statement.close
      database.query("SELECT 'package-private'")
    end
    [200, {}, []]
  }, runtime: runtime)
  request.call(Rack::MockRequest.env_for('/?value=package-private'))
end
abort 'Database findings were not accepted' unless runtime.force_flush(timeout: 5)
abort 'Expected only the two SQL templates' unless peer.receiver.findings.values.count { |event| event.rule == 'sql_injection' } == 2
postgres.close
mysql.close
puts 'Installed Rack, trace, protobuf, SBOM and API-only HTTP smoke passed.'
runtime.shutdown
peer.close
traces.shutdown

require 'beacon/security/proto/beacon/security/v1/export_services_pb'
receiver = SemanticReceiver.new
service = Class.new(Beacon::Security::V1::SecurityExportService::Service) do
  define_method(:export_findings) { |request, _call| receiver.receive(request) }
  define_method(:publish_sbom) { |request, _call| receiver.receive(request) }
end.new
server = GRPC::RpcServer.new
port = server.add_http2_port('127.0.0.1:0', :this_port_is_insecure)
server.handle(service)
worker = Thread.new { server.run_till_terminated }
server.wait_till_running
configuration = Beacon::Security::Configuration.new('BEACON_SECURITY_ENABLED' => 'true', 'BEACON_SECURITY_EXPORTER_MODE' => 'grpc',
                                                    'BEACON_SECURITY_EXPORTER_ENDPOINT' => "http://127.0.0.1:#{port}")
runtime = Beacon::Security.start(configuration: configuration, resource: resource)
app = Beacon::Security::Middleware.new(lambda { |_env|
  File.read(File::NULL)
  [200, {}, []]
}, runtime: runtime)
app.call(Rack::MockRequest.env_for('/?path=%2Fdev%2Fnull'))
abort 'Installed gRPC smoke failed' unless runtime.force_flush(timeout: 5) && receiver.findings.size == 1 && receiver.inventory
runtime.shutdown
server.stop
worker.join(1)
puts 'Installed gRPC finding and SBOM smoke passed.'
