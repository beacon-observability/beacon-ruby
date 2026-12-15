# frozen_string_literal: true

require 'test_helper'
require 'http_peer'

class DeadlineTest < Minitest::Test
  Operation = Beacon::Security::Transport::Operation
  Proto = Beacon::Security::Wire::Proto

  def test_cancelled_dns_cannot_connect_after_resolver_returns
    peer = HTTPPeer.new
    entered = Queue.new
    release = Queue.new
    addresses = Addrinfo.getaddrinfo('127.0.0.1', peer.port, nil, :STREAM)
    original = Addrinfo.method(:getaddrinfo)
    Addrinfo.define_singleton_method(:getaddrinfo) do |*|
      entered << true
      release.pop
      addresses
    end
    config = Beacon::Security::Configuration.new('BEACON_SECURITY_EXPORTER_MODE' => 'http', 'BEACON_SECURITY_EXPORTER_ENDPOINT' => "http://localhost:#{peer.port}")
    transport = Beacon::Security::Transport::HTTP.new(config, config.endpoint(:findings))
    request = Proto::ExportFindingsRequest.new
    operation = Operation.new(Operation.now + 1)
    result = Queue.new
    worker = Thread.new do
      transport.call(request, Proto::ExportFindingsResponse, operation)
    rescue Operation::Cancelled
      result << :cancelled
    end
    assert entered.pop(timeout: 1)
    operation.cancel
    assert_equal :cancelled, result.pop(timeout: 1)
    release << true
    worker.join(1)
    sleep 0.03
    assert_empty peer.received
  ensure
    Addrinfo.define_singleton_method(:getaddrinfo, original) if original
    release << true if release
    peer&.close
  end

  def test_expired_operation_closes_an_unregistered_resource
    resource = StringIO.new
    operation = Operation.new(Operation.now - 1)
    assert_raises(Operation::Expired) { operation.own(resource) }
    assert_predicate resource, :closed?
  end

  def test_slow_tls_handshake_cannot_reset_deadline
    listener = TCPServer.new('127.0.0.1', 0)
    server = Thread.new do
      client = listener.accept
      sleep 0.2
    ensure
      client&.close
    end
    config = Beacon::Security::Configuration.new('BEACON_SECURITY_EXPORTER_MODE' => 'http', 'BEACON_SECURITY_EXPORTER_ENDPOINT' => "https://127.0.0.1:#{listener.addr[1]}")
    transport = Beacon::Security::Transport::HTTP.new(config, config.endpoint(:findings))
    start = Operation.now
    assert_raises(Operation::Expired) { transport.call(Proto::ExportFindingsRequest.new, Proto::ExportFindingsResponse, Operation.new(Operation.now + 0.05)) }
    assert_operator Operation.now - start, :<, 0.15
  ensure
    listener&.close
    server&.join(1)
  end
end
