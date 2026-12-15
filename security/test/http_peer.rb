# frozen_string_literal: true

require 'socket'
require 'zlib'
require_relative 'semantic_receiver'

# Real socket peer that parses each transmitted protobuf before acknowledging it.
class HTTPPeer
  attr_reader :port, :received, :receiver

  def initialize(tls: nil, &response)
    @server = TCPServer.new('127.0.0.1', 0)
    @port = @server.addr[1]
    @listener = tls ? OpenSSL::SSL::SSLServer.new(@server, tls) : @server
    @response = response
    @received = Queue.new
    @receiver = SemanticReceiver.new
    @clients = []
    @workers = []
    @thread = Thread.new do
      loop do
        socket = @listener.accept
        @clients << socket
        @workers << Thread.new(socket) { |client| handle(client) }
      rescue OpenSSL::SSL::SSLError
        next
      end
    rescue IOError, Errno::EBADF
      nil
    end
  end

  def close
    @server.close
    @clients.each do |client|
      client.close
    rescue StandardError
      nil
    end
    @thread.join(1)
    @workers.each { |worker| worker.join(1) }
  end

  private

  def handle(client)
    line = client.gets("\r\n")
    return unless line

    headers = {}
    until (entry = client.gets("\r\n")) == "\r\n"
      return unless entry

      key, value = entry.split(':', 2)
      headers[key.downcase] = value.strip
    end
    raw = client.read(Integer(headers.fetch('content-length')))
    raw = Zlib.gunzip(raw) if headers['content-encoding'] == 'gzip'
    path = line.split[1]
    type = path.include?('findings') ? SemanticReceiver::Proto::ExportFindingsRequest : SemanticReceiver::Proto::PublishSbomRequest
    request = type.decode(raw)
    @received << [path, headers, request, raw.bytesize]
    response = @receiver.receive(request)
    if @response
      @response.call(client, response, request, headers)
    else
      body = response.class.encode(response)
      client.write("HTTP/1.1 200 OK\r\nContent-Type: application/x-protobuf\r\nContent-Length: #{body.bytesize}\r\n\r\n".b + body)
    end
  rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
    nil
  ensure
    client.close
  end
end
