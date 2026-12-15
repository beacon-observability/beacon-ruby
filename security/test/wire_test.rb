# frozen_string_literal: true

require 'test_helper'
require 'beacon/security/wire'
require 'semantic_receiver'

class WireTest < Minitest::Test
  FIXTURES = File.join(__dir__, 'fixtures/test-vectors/security-wire-v1')
  Wire = Beacon::Security::Wire
  Proto = Wire::Proto

  def test_every_shared_request_round_trips_with_types_and_presence
    manifest = JSON.parse(File.read(File.join(FIXTURES, 'manifest.json')))
    assert_equal 33, manifest['vectors'].size
    manifest['vectors'].each do |vector|
      type = vector['type'].end_with?('ExportFindingsRequest') ? Proto::ExportFindingsRequest : Proto::PublishSbomRequest
      value = type.decode(File.binread(File.join(FIXTURES, vector['name'], 'request.bin')))
      assert_equal value, type.decode(type.encode(value)), vector['name']
      expected = type.decode_json(File.read(File.join(FIXTURES, vector['name'], 'request.json')))
      # Unknown additive fields are intentionally absent from the JSON projection.
      assert_equal JSON.parse(type.encode_json(expected)), JSON.parse(type.encode_json(value)), vector['name']
      assert_instance_of Proto::ExportContext, value.context
      response = SemanticReceiver.new.receive(value)
      expected_response = response.class.decode_json(File.read(File.join(FIXTURES, vector['name'], 'response.json')))
      assert_equal expected_response, response, vector['name']
      if vector['valid']
        Wire.validate_request!(value)
      else
        assert_raises(ArgumentError, vector['name']) { Wire.validate_request!(value) }
      end
      event = value.is_a?(Proto::ExportFindingsRequest) ? value.findings.first : value.snapshot
      assert_instance_of Integer, event.time_unix_nano
    end
    optional = fixture('finding-optional-zero').findings.first
    assert_predicate optional.request, :has_status_code?
    assert_equal 0, optional.request.status_code
    assert_predicate optional.evidence.sources.first, :has_value_length?
    assert_predicate optional.evidence.propagation.first, :has_parent_id?
    assert_predicate optional.evidence.ranges.first, :has_end?
    multipart = fixture('sbom-multipart-0', Proto::PublishSbomRequest).snapshot
    assert_predicate multipart, :has_part_index?
    assert_equal 0, multipart.part_index
    resource = fixture('finding-resource-values').context.resource.attributes.to_h { |entry| [entry.key, entry.value] }
    assert_equal :string_value, resource['service.name'].value
    values = resource.values.find { |entry| entry.value == :array_value }.array_value.values
    assert_equal 2, values.size
    assert_nil values[0].value
  end

  def test_snapshot_hash_positive_and_invalid_inputs
    # Parse each invalid input independently: Ruby rejects lone surrogate JSON before hashing.
    source = File.read(File.join(FIXTURES, 'snapshot-hash-v1.json'))
    valid_document = source.sub(/,\s*"invalid_inputs".*\z/m, '}')
    vectors = JSON.parse(valid_document)['vectors']
    assert_equal 11, vectors.size
    vectors.each do |vector|
      assert_equal vector['canonical_json'].b, Wire.canonical_dependencies(vector['dependencies']).b, vector['name']
      assert_equal vector['sha256'], Wire.snapshot_hash(vector['dependencies']), vector['name']
    end
    invalid = source.split('"invalid_inputs":', 2).last
    # Object boundaries in the fixed negative fixtures contain only one dependency.
    inputs = invalid.scan(/\{\s*"name":\s*"[^"]+",\s*"dependencies":\s*\[.*?\]\s*\}/m)
    assert_equal 5, inputs.size
    inputs.each { |input| assert_raises(ArgumentError, JSON::ParserError, KeyError) { Wire.snapshot_hash(JSON.parse(input)['dependencies']) } }
    assert_raises(ArgumentError) { Wire.snapshot_hash([{ 'name' => (+"\xff").force_encoding(Encoding::UTF_8) }]) }
  end

  def test_partial_success_vectors
    vectors = JSON.parse(File.read(File.join(FIXTURES, 'partial-success-v1.json')))['vectors']
    assert_equal 5, vectors.size
    vectors.each do |vector|
      response = Proto::ExportFindingsResponse.decode_json(JSON.generate(vector['response']))
      if vector['valid']
        retry_ids, failed_ids, = Beacon::Security::Exporter.partial(response, vector['request_event_ids'])
        assert_equal vector['retry_event_ids'], retry_ids
        assert_equal vector['failed_event_ids'], failed_ids
      else
        assert_raises(Beacon::Security::Transport::Failure) { Beacon::Security::Exporter.partial(response, vector['request_event_ids']) }
      end
    end
  end

  def test_resource_mapping_preserves_kinds_slots_and_redacts_exporter_arguments
    mapped = Wire.context({ 'text' => 'hello', 'int' => 9_223_372_036_854_775_807, 'float' => 1.5, 'bool' => false,
                            'bytes' => "\xff".b, 'array' => [1, nil, false, 'last'], 'map' => { 'x' => true },
                            'process.command_args' => ['ruby', 'BEACON_SECURITY_EXPORTER_HEADERS=authorization=private', 3, nil, '--beacon.security.exporter.headers', 'private-adjacent', '-Dotel.exporter.otlp.headers=private-dotted'] })
    attrs = mapped.resource.attributes.to_h { |entry| [entry.key, entry.value] }
    assert_equal :int_value, attrs['int'].value
    assert_equal 9_223_372_036_854_775_807, attrs['int'].int_value
    assert_equal :bool_value, attrs['bool'].value
    assert_equal :double_value, attrs['float'].value
    assert_equal :bytes_value, attrs['bytes'].value
    assert_equal :kvlist_value, attrs['map'].value
    assert_equal 4, attrs['array'].array_value.values.size
    assert_nil attrs['array'].array_value.values[1].value
    refute_includes Proto::ExportContext.encode(mapped), 'private'
    refute attrs.key?('process.command_args')
  end

  def test_both_signals_filter_a_copy_of_the_resource
    resource = { 'process.command' => 'marker', 'process.command_line' => 'tool --token marker',
                 'process.command_args' => ['tool', '--token', 'marker'], 'process.owner' => 'marker',
                 'apiKey' => 'marker', 'links' => ['https://example.invalid/?token=marker'] }
    context = Wire.context(resource)
    [Proto::ExportFindingsRequest, Proto::PublishSbomRequest].each do |type|
      refute_includes type.encode(type.new(context: context)), 'marker'
    end
    assert_equal 'marker', resource['process.command_args'].last
  end

  def test_snapshot_part_fields_must_be_paired
    %i[part_index part_count].each do |field|
      part = fixture('sbom-multipart-0', Proto::PublishSbomRequest).snapshot
      Wire.validate_snapshot!(part)
      part.public_send("clear_#{field}")
      assert_raises(ArgumentError) { Wire.validate_snapshot!(part) }
    end
  end

  def test_integer_nanoseconds_and_invalid_calendar_values
    assert_equal 1_790_899_200_123_456_789, Wire.nanos('2026-10-02T00:00:00.123456789Z')
    ['2026-02-30T00:00:00Z', '2026-10-02T00:00:60Z', '1970-01-01T00:00:00Z', 'bad', '2263-01-01T00:00:00Z'].each do |value|
      assert_raises(ArgumentError) { Wire.nanos(value) }
    end
  end

  private

  def fixture(name, type = Proto::ExportFindingsRequest)
    type.decode(File.binread(File.join(FIXTURES, name, 'request.bin')))
  end
end
