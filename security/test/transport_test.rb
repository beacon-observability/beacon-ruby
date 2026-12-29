# frozen_string_literal: true

require 'test_helper'
require 'http_peer'
require 'beacon/security/transport/grpc'
require 'beacon/security/proto/beacon/security/v1/export_services_pb'

class TransportTest < Minitest::Test
  Proto = Beacon::Security::Wire::Proto
  Operation = Beacon::Security::Transport::Operation
  Failure = Beacon::Security::Transport::Failure

  def setup
    @peers = []
    @channels = []
    @request = Proto::ExportFindingsRequest.decode(File.binread(File.join(__dir__, 'fixtures/test-vectors/security-wire-v1/finding-full/request.bin')))
  end

  def teardown
    @peers.each(&:close)
    @channels.each(&:close)
  end

  def test_http_real_payload_headers_routes_compression_and_override
    %w[gzip none].each do |compression|
      peer = peer()
      response, = http(peer, 'BEACON_SECURITY_EXPORTER_COMPRESSION' => compression, 'BEACON_SECURITY_EXPORTER_HEADERS' => 'authorization=Bearer%20test%2Cvalue+literal').call(@request, Proto::ExportFindingsResponse, Operation.new(Operation.now + 1))
      assert_nil response.partial_success
      path, headers, request, = peer.received.pop(timeout: 1)
      assert_equal '/v1/security/findings', path
      assert_equal @request, request
      assert_equal 'Bearer test,value+literal', headers['authorization']
      assert_equal "beacon-ruby/#{Beacon::Security::VERSION}", headers['user-agent']
      assert_equal 'application/x-protobuf', headers['content-type']
      compression == 'gzip' ? assert_equal('gzip', headers['content-encoding']) : assert_nil(headers['content-encoding'])
    end
    peer = peer()
    http(peer, 'BEACON_SECURITY_FINDINGS_EXPORTER_ENDPOINT' => "http://127.0.0.1:#{peer.port}/custom/findings").call(@request, Proto::ExportFindingsResponse, Operation.new(Operation.now + 1))
    assert_equal '/custom/findings', peer.received.pop(timeout: 1).first
  end

  def test_sbom_route_and_context
    peer = peer()
    config = configuration(peer)
    transport = Beacon::Security::Transport::HTTP.new(config, config.endpoint(:sbom))
    request = Proto::PublishSbomRequest.decode(File.binread(File.join(__dir__, 'fixtures/test-vectors/security-wire-v1/sbom-empty/request.bin')))
    transport.call(request, Proto::PublishSbomResponse, Operation.new(Operation.now + 1))
    assert_equal '/v1/security/sbom/snapshots', peer.received.pop(timeout: 1).first
    assert_empty peer.receiver.inventory[:dependencies]
  end

  def test_retry_status_and_hints_differ_from_size_and_permanent_errors
    { 429 => [true, false], 503 => [true, false], 413 => [false, true], 401 => [false, false], 302 => [false, false] }.each do |status, (retryable, size)|
      peer = peer { |client, *_| client.write("HTTP/1.1 #{status} Error\r\nContent-Length: 0\r\nRetry-After: 2\r\nLink: <a>\r\nLink: <b>\r\nLocation: http://localhost:1\r\n\r\n") }
      error = assert_raises(Failure) { http(peer).call(@request, Proto::ExportFindingsResponse, Operation.new(Operation.now + 1)) }
      assert_equal retryable, error.retryable
      assert_equal size, error.too_large
      assert_equal 2, error.retry_after if retryable || size
    end
  end

  def test_malformed_truncated_oversized_responses_never_become_success
    base = "HTTP/1.1 200 OK\r\nContent-Type: application/x-protobuf\r\n"
    responses = ["HTTP/1.1 200 OK\r\nContent-Length: 0\r\nContent-Type: text/plain\r\n\r\n", "BAD\r\n\r\n",
                 "#{base}Content-Length: 3\r\n\r\nx", base.b + "Content-Length: 1\r\n\r\n\xff".b,
                 "#{base}Content-Length: 1048577\r\n\r\n", "#{base}Content-Length: 0\r\nContent-Length: 0\r\n\r\n",
                 "#{base}Transfer-Encoding: chunked\r\nContent-Length: 0\r\n\r\n", "#{base}Transfer-Encoding: unknown\r\n\r\n",
                 "#{base}Content-Encoding: deflate\r\nContent-Length: 0\r\n\r\n", base + "X: #{'x' * 17_000}\r\n\r\n",
                 "#{base}Transfer-Encoding: chunked\r\n\r\n0;bad=\r\n\r\n", "#{base}Transfer-Encoding: chunked\r\n\r\nzz\r\n", "#{base}Transfer-Encoding: chunked\r\n\r\n1\r\nxBAD",
                 "#{base}Transfer-Encoding: chunked\r\n\r\n0\r\nContent-Length: 0\r\n\r\n",
                 "#{base}Transfer-Encoding: chunked\r\n\r\n0\r\nBad Field: x\r\n\r\n",
                 "#{base}Transfer-Encoding: chunked\r\n\r\n0\r\n" + ("X: #{'x' * 1024}\r\n" * 17) + "\r\n",
                 "HTTP/1.1 101 Switching Protocols\r\n\r\n#{base}Content-Length: 0\r\n\r\n",
                 ("HTTP/1.1 103 Early Hints\r\n\r\n" * 9) + "#{base}Content-Length: 0\r\n\r\n"]
    [Zlib.gzip('x' * 1_048_577), Zlib.gzip('').byteslice(0...-1), "#{Zlib.gzip('')}trailing"].each do |body|
      responses << (base.b + "Content-Encoding: gzip\r\nContent-Length: #{body.bytesize}\r\n\r\n".b + body)
    end
    responses.each do |raw|
      peer = peer { |client, *_| client.write(raw) }
      assert_raises(Failure) { http(peer).call(@request, Proto::ExportFindingsResponse, Operation.new(Operation.now + 1)) }
    end
  end

  def test_skips_informational_responses_and_uses_final_status
    hints = "HTTP/1.1 103 Early Hints\r\nLink: <a>\r\n\r\nHTTP/1.1 100 Continue\r\n\r\n"
    peer = peer { |client, *_| client.write("#{hints}HTTP/1.1 200 OK\r\nContent-Type: application/x-protobuf\r\nContent-Length: 0\r\n\r\n") }
    response, = http(peer).call(@request, Proto::ExportFindingsResponse, Operation.new(Operation.now + 1))
    assert_instance_of Proto::ExportFindingsResponse, response

    peer = peer { |client, *_| client.write("#{hints}HTTP/1.1 503 Busy\r\nContent-Length: 0\r\nRetry-After: 2\r\n\r\n") }
    error = assert_raises(Failure) { http(peer).call(@request, Proto::ExportFindingsResponse, Operation.new(Operation.now + 1)) }
    assert error.retryable
    assert_equal 2, error.retry_after
  end

  def test_valid_chunked_gzip_and_close_delimited_responses
    body = Proto::ExportFindingsResponse.encode(Proto::ExportFindingsResponse.new(partial_success: Proto::PartialSuccess.new))
    ["Transfer-Encoding: chunked\r\n\r\n#{body.bytesize.to_s(16)};abc=token;note=\"a;b\"\r\n#{body}\r\n0;done\r\nServer-Timing: db;dur=12\r\nX-Info: 1\r\n\r\n",
     "Content-Encoding: gzip\r\nContent-Length: #{Zlib.gzip(body).bytesize}\r\n\r\n".b + Zlib.gzip(body), "\r\n#{body}"].each do |suffix|
      peer = peer { |client, *_| client.write("HTTP/1.1 200 OK\r\nContent-Type: application/x-protobuf\r\n".b + suffix) }
      response, = http(peer).call(@request, Proto::ExportFindingsResponse, Operation.new(Operation.now + 1))
      refute_nil response.partial_success
    end
  end

  def test_slow_bytes_obey_absolute_budget_and_cancel
    peer = peer do |client, *_|
      "HTTP/1.1 200 OK\r\nContent-Type: application/x-protobuf\r\nContent-Length: 0\r\n\r\n".each_byte do |byte|
        client.write(byte.chr)
        sleep 0.01
      end
    end
    start = Operation.now
    assert_raises(Operation::Expired) { http(peer).call(@request, Proto::ExportFindingsResponse, Operation.new(Operation.now + 0.06)) }
    assert_operator Operation.now - start, :<, 0.3
    peer.received.pop(timeout: 1)
    operation = Operation.new(Operation.now + 5)
    result = Queue.new
    worker = Thread.new do
      http(peer).call(@request, Proto::ExportFindingsResponse, operation)
    rescue Operation::Cancelled
      result << :cancelled
    end
    peer.received.pop(timeout: 1)
    operation.cancel
    assert_equal :cancelled, result.pop(timeout: 1)
    worker.join(1)
  end

  def test_real_grpc_rpc_metadata_compression_and_quota
    receiver = SemanticReceiver.new
    service = Class.new(Proto::SecurityExportService::Service) do
      define_method(:export_findings) do |request, call|
        raise GRPC::ResourceExhausted, 'quota' if call.metadata['x-quota']

        receiver.receive(request)
      end
      define_method(:publish_sbom) { |request, _call| receiver.receive(request) }
    end.new
    server = GRPC::RpcServer.new
    port = server.add_http2_port('127.0.0.1:0', :this_port_is_insecure)
    server.handle(service)
    worker = Thread.new { server.run_till_terminated }
    server.wait_till_running
    %w[gzip none].each do |compression|
      config = Beacon::Security::Configuration.new('BEACON_SECURITY_EXPORTER_MODE' => 'grpc', 'BEACON_SECURITY_EXPORTER_ENDPOINT' => "http://127.0.0.1:#{port}",
                                                   'BEACON_SECURITY_EXPORTER_COMPRESSION' => compression, 'BEACON_SECURITY_EXPORTER_HEADERS' => 'authorization=Bearer%20test')
      transport = Beacon::Security::Transport::GRPC.new(config, config.endpoint(:findings))
      @channels << transport
      response, = transport.call(@request, Proto::ExportFindingsResponse, Operation.new(Operation.now + 1))
      assert_nil response.partial_success
    end
    assert_equal 1, receiver.findings.size
    config = Beacon::Security::Configuration.new('BEACON_SECURITY_EXPORTER_MODE' => 'grpc', 'BEACON_SECURITY_EXPORTER_ENDPOINT' => "http://127.0.0.1:#{port}", 'BEACON_SECURITY_EXPORTER_HEADERS' => 'x-quota=true')
    transport = Beacon::Security::Transport::GRPC.new(config, config.endpoint(:findings))
    @channels << transport
    error = assert_raises(Failure) { transport.call(@request, Proto::ExportFindingsResponse, Operation.new(Operation.now + 1)) }
    assert error.retryable
    refute error.too_large
    assert_nil error.cause
  ensure
    server&.stop
    worker&.join(1)
  end

  private

  def peer(**options, &block)
    HTTPPeer.new(**options, &block).tap { |value| @peers << value }
  end

  def configuration(peer, values = {})
    Beacon::Security::Configuration.new({ 'BEACON_SECURITY_EXPORTER_MODE' => 'http', 'BEACON_SECURITY_EXPORTER_ENDPOINT' => "http://127.0.0.1:#{peer.port}" }.merge(values))
  end

  def http(peer, values = {})
    config = configuration(peer, values)
    Beacon::Security::Transport::HTTP.new(config, config.endpoint(:findings))
  end
end
