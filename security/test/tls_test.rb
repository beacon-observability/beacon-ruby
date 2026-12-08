# frozen_string_literal: true

require 'test_helper'
require 'tmpdir'
require 'http_peer'
require 'beacon/security/transport/grpc'
require 'beacon/security/proto/beacon/security/v1/export_services_pb'

class TlsTest < Minitest::Test
  Operation = Beacon::Security::Transport::Operation
  Proto = Beacon::Security::Wire::Proto

  def setup
    @directory = Dir.mktmpdir
    @root_key, @root = certificate('test-root', authority: true)
    @intermediate_key, @intermediate = certificate('test-intermediate', authority: true, issuer: @root, issuer_key: @root_key)
    @server_key, @server = certificate('localhost', issuer: @root, issuer_key: @root_key, usage: 'serverAuth', san: 'DNS:localhost,IP:127.0.0.1')
    @client_key, @client = certificate('test-client', issuer: @intermediate, issuer_key: @intermediate_key, usage: 'clientAuth')
    { 'ca.pem' => @root.to_pem, 'client.pem' => @client.to_pem + @intermediate.to_pem, 'key.pem' => @client_key.to_pem }.each do |name, contents|
      File.write(File.join(@directory, name), contents)
    end
    @request = Proto::ExportFindingsRequest.decode(File.binread(File.join(__dir__, 'fixtures/test-vectors/security-wire-v1/finding-full/request.bin')))
  end

  def teardown
    @peer&.close
    FileUtils.remove_entry(@directory)
  end

  def test_http_mtls_sends_entire_client_chain_and_checks_server_identity
    context = OpenSSL::SSL::SSLContext.new
    context.cert = @server
    context.key = @server_key
    context.verify_mode = OpenSSL::SSL::VERIFY_PEER | OpenSSL::SSL::VERIFY_FAIL_IF_NO_PEER_CERT
    store = OpenSSL::X509::Store.new
    store.add_cert(@root)
    context.cert_store = store
    @peer = HTTPPeer.new(tls: context)
    config = configuration('http', @peer.port)
    assert_empty config.errors
    transport = Beacon::Security::Transport::HTTP.new(config, config.endpoint(:findings))
    response, = transport.call(@request, Proto::ExportFindingsResponse, Operation.new(Operation.now + 1))
    assert_nil response.partial_success
    assert_equal 1, @peer.receiver.findings.size
    bad = configuration('http', @peer.port, 'BEACON_SECURITY_EXPORTER_TLS_CA_FILE' => nil)
    assert_raises(Beacon::Security::Transport::Failure) do
      Beacon::Security::Transport::HTTP.new(bad, bad.endpoint(:findings)).call(@request, Proto::ExportFindingsResponse, Operation.new(Operation.now + 1))
    end
  end

  def test_grpc_mtls_with_full_client_chain_and_real_both_rpcs
    receiver = SemanticReceiver.new
    service = Class.new(Proto::SecurityExportService::Service) do
      define_method(:export_findings) { |request, _call| receiver.receive(request) }
      define_method(:publish_sbom) { |request, _call| receiver.receive(request) }
    end.new
    credentials = GRPC::Core::ServerCredentials.new(@root.to_pem, [{ private_key: @server_key.to_pem, cert_chain: @server.to_pem }], true)
    server = GRPC::RpcServer.new
    port = server.add_http2_port('127.0.0.1:0', credentials)
    server.handle(service)
    worker = Thread.new { server.run_till_terminated }
    server.wait_till_running
    config = configuration('grpc', port)
    transport = Beacon::Security::Transport::GRPC.new(config, config.endpoint(:findings))
    response, = transport.call(@request, Proto::ExportFindingsResponse, Operation.new(Operation.now + 2))
    assert_nil response.partial_success
    snapshot = Proto::PublishSbomRequest.decode(File.binread(File.join(__dir__, 'fixtures/test-vectors/security-wire-v1/sbom-empty/request.bin')))
    transport.call(snapshot, Proto::PublishSbomResponse, Operation.new(Operation.now + 2))
    assert_equal 1, receiver.findings.size
    assert_empty receiver.inventory[:dependencies]
  ensure
    transport&.close
    server&.stop
    worker&.join(1)
  end

  def test_tls_validation_failure_does_not_echo_paths_or_values
    config = configuration('http', 1, 'BEACON_SECURITY_EXPORTER_TLS_KEY_FILE' => File.join(@directory, 'private-secret-missing'))
    refute_empty config.errors
    assert_nil config.endpoint(:findings)
    refute_includes config.errors.join, 'private-secret'
  end

  private

  def configuration(mode, port, values = {})
    Beacon::Security::Configuration.new({ 'BEACON_SECURITY_EXPORTER_MODE' => mode, 'BEACON_SECURITY_EXPORTER_ENDPOINT' => "https://127.0.0.1:#{port}",
                                          'BEACON_SECURITY_EXPORTER_TLS_CA_FILE' => File.join(@directory, 'ca.pem'),
                                          'BEACON_SECURITY_EXPORTER_TLS_CERT_FILE' => File.join(@directory, 'client.pem'),
                                          'BEACON_SECURITY_EXPORTER_TLS_KEY_FILE' => File.join(@directory, 'key.pem') }.merge(values))
  end

  def certificate(name, authority: false, issuer: nil, issuer_key: nil, **options)
    usage = options[:usage]
    san = options[:san]
    key = OpenSSL::PKey::RSA.new(2048)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = SecureRandom.random_number(2**64)
    cert.subject = OpenSSL::X509::Name.parse("/CN=#{name}")
    cert.issuer = issuer ? issuer.subject : cert.subject
    cert.public_key = key.public_key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 3600
    factory = OpenSSL::X509::ExtensionFactory.new
    factory.subject_certificate = cert
    factory.issuer_certificate = issuer || cert
    cert.add_extension(factory.create_extension('basicConstraints', authority ? 'CA:TRUE' : 'CA:FALSE', true))
    cert.add_extension(factory.create_extension('keyUsage', authority ? 'keyCertSign,cRLSign' : 'digitalSignature,keyEncipherment', true))
    cert.add_extension(factory.create_extension('extendedKeyUsage', usage)) if usage
    cert.add_extension(factory.create_extension('subjectAltName', san)) if san
    cert.sign(issuer_key || key, OpenSSL::Digest.new('SHA256'))
    [key, cert]
  end
end
