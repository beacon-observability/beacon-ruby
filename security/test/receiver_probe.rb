# frozen_string_literal: true

require 'json'
require 'beacon/security'
require 'beacon/security/wire'
require 'beacon/security/transport/http'
require 'beacon/security/transport/grpc'

root = File.join(__dir__, 'fixtures/test-vectors/security-wire-v1')
run = ENV.fetch('BEACON_VALIDATION_RUN')
config = Beacon::Security::Configuration.new
abort config.errors.join('; ') unless config.errors.empty?
klass = config.mode == 'grpc' ? Beacon::Security::Transport::GRPC : Beacon::Security::Transport::HTTP
results = []
JSON.parse(File.read(File.join(root, 'manifest.json')))['vectors'].each do |vector|
  finding = vector['type'].end_with?('ExportFindingsRequest')
  request_type = finding ? Beacon::Security::V1::ExportFindingsRequest : Beacon::Security::V1::PublishSbomRequest
  response_type = finding ? Beacon::Security::V1::ExportFindingsResponse : Beacon::Security::V1::PublishSbomResponse
  request = request_type.decode(File.binread(File.join(root, vector['name'], 'request.bin')))
  service = "#{run}-#{vector['name']}"
  request.context.producer = Beacon::Security::V1::ProducerInfo.new(language: 'ruby', language_version: RUBY_VERSION, implementation: 'beacon-security', implementation_version: Beacon::Security::VERSION)
  request.context.scope = Beacon::Security::V1::InstrumentationScope.new(name: 'io.beacon.security', version: Beacon::Security::VERSION)
  request.context.resource.attributes.reject! { |attribute| attribute.key == 'service.name' }
  request.context.resource.attributes << Beacon::Security::V1::KeyValue.new(key: 'service.name', value: Beacon::Security::V1::AttributeValue.new(string_value: service))
  instance = SecureRandom.uuid
  events = finding ? request.findings : [request.snapshot]
  events.each do |event|
    event.instance_id = instance
    event.event_id = "#{service}-#{event.event_id}" unless event.event_id.empty?
    event.time_unix_nano = Beacon::Security::Wire.nanos(Time.now) if event.time_unix_nano.positive?
    event.collection_id = "#{service}-#{event.collection_id}" unless finding
  end
  transport = klass.new(config, config.endpoint(finding ? :findings : :sbom))
  begin
    response, = transport.call(request, response_type, Beacon::Security::Transport::Operation.new(Beacon::Security::Transport::Operation.now + 5))
    rejected = response.partial_success&.rejected&.map { |entry| { id: entry.event_id, code: entry.code, retryable: entry.retryable } } || []
    expected = JSON.parse(File.read(File.join(root, vector['name'], 'response.json')))
    expected_rejections = Array(expected.dig('partial_success', 'rejected')).map do |row|
      id = row.fetch('event_id', '')
      { id: id.empty? ? id : "#{service}-#{id}", code: row.fetch('code'), retryable: row.fetch('retryable') }
    end
    count = response.partial_success&.rejected_events || 0
    conforms = count == expected_rejections.size && rejected.sort_by { |row| row[:id] } == expected_rejections.sort_by { |row| row[:id] }
    accepted = events.map(&:event_id) - rejected.map { |entry| entry[:id] }
    results << { name: vector['name'], expected_valid: vector['valid'], service: service, instance: instance, sent_ids: events.map(&:event_id), accepted_ids: accepted, rejected: rejected,
                 conforms: conforms }
  rescue Beacon::Security::Transport::Failure
    results << { name: vector['name'], expected_valid: vector['valid'], service: service, instance: instance, sent_ids: events.map(&:event_id), accepted_ids: [], rejected_transport: true, conforms: false, unverified: true }
  ensure
    transport.close if transport.respond_to?(:close)
  end
end
puts JSON.pretty_generate(results)
