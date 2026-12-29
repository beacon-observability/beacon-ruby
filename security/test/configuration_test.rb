# frozen_string_literal: true

require 'test_helper'

class ConfigurationTest < Minitest::Test
  def configuration(**values)
    Beacon::Security::Configuration.new({ 'BEACON_SECURITY_EXPORTER_MODE' => 'http', 'BEACON_SECURITY_EXPORTER_ENDPOINT' => 'http://localhost:9529/base' }.merge(values.transform_keys(&:to_s)))
  end

  def test_defaults_and_all_canonical_keys
    config = Beacon::Security::Configuration.new({ 'OTEL_LOGS_EXPORTER' => 'otlp', 'OTEL_EXPORTER_OTLP_LOGS_ENDPOINT' => 'http://localhost:1' })
    assert_equal 'none', config.mode
    assert_nil config.endpoint(:findings)
    assert_empty config.errors
    config = Beacon::Security::Configuration.new({ 'beacon.security.exporter.mode' => 'http', 'beacon.security.exporter.endpoint' => 'https://localhost',
                                                   'beacon.security.exporter.batch.max_events' => '3', 'beacon.security.findings.exporter.enabled' => 'false' })
    assert_nil config.endpoint(:findings)
    assert_equal 'https://localhost/v1/security/sbom/snapshots', config.endpoint(:sbom).to_s
    assert_equal 3, config.limits['batch.max_events']
    assert_equal 8, config.limits.size
  end

  def test_endpoints_headers_and_literal_plus
    config = configuration('BEACON_SECURITY_FINDINGS_EXPORTER_ENDPOINT' => 'http://localhost:2/complete', 'BEACON_SECURITY_EXPORTER_HEADERS' => ' Authorization =Bearer%20a%2Cb+c=x,x-tag=two words')
    assert_empty config.errors
    assert_equal 'http://localhost:2/complete', config.endpoint(:findings).to_s
    assert_equal '/base/v1/security/sbom/snapshots', config.endpoint(:sbom).path
    assert_equal 'Bearer a,b+c=x', config.headers['authorization']
    assert_equal 'two words', config.headers['x-tag']
  end

  def test_bad_headers_and_transport_values_fail_at_configuration_without_credentials
    ['x=bad%0d%0avalue', 'x=bad%00', 'x=bad%ff', 'x=%zz', 'x=中文', 'broken', '=value', 'x=y,', 'x-bin=abc'].each do |headers|
      assert_closed configuration('BEACON_SECURITY_EXPORTER_HEADERS' => headers)
    end
    Beacon::Security::Configuration::RESERVED.each { |name| assert_closed configuration('BEACON_SECURITY_EXPORTER_HEADERS' => "#{name}=private") }
    %w[unknown otlp].each { |mode| assert_closed configuration('BEACON_SECURITY_EXPORTER_MODE' => mode) }
    assert_closed configuration('BEACON_SECURITY_EXPORTER_TIMEOUT_MS' => '0')
    assert_closed configuration('BEACON_SECURITY_EXPORTER_COMPRESSION' => 'zip')
    config = configuration('BEACON_SECURITY_EXPORTER_ENDPOINT' => 'http://user:secret@localhost')
    assert_closed config
    refute_includes config.errors.join, 'secret'
    config = configuration('BEACON_SECURITY_FINDINGS_EXPORTER_ENDPOINT' => 'invalid')
    assert_nil config.endpoint(:findings)
    refute_nil config.endpoint(:sbom)
    assert_closed configuration('BEACON_SECURITY_EXPORTER_MODE' => 'grpc')
    assert_closed configuration('BEACON_SECURITY_EXPORTER_TLS_CERT_FILE' => '/missing')
  end

  private

  def assert_closed(config)
    refute_empty config.errors
    assert_nil config.endpoint(:findings)
  end
end
