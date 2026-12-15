# frozen_string_literal: true

require 'socket'
require 'openssl'
require 'zlib'
require 'stringio'
require 'time'
require_relative 'operation'

module Beacon
  module Security
    module Transport
      # Small HTTP/1.1 adapter with bounded framing and cancellable nonblocking I/O.
      # Net::HTTP's per-read timeouts alone cannot bound a trickled response, and it
      # exposes no public concurrent cancellation API. No host SDK transport is owned.
      class HTTP
        MAX_RESPONSE_BYTES = 1_048_576
        MAX_HEADER_BYTES = 16_384
        MAX_INFORMATIONAL = 8
        RESPONSE_FIELDS = %w[content-length transfer-encoding content-type content-encoding retry-after].freeze
        FORBIDDEN_TRAILERS = (RESPONSE_FIELDS + %w[host connection trailer upgrade]).freeze

        # @param configuration [Configuration] validated independent settings
        # @param endpoint [URI::HTTP] complete signal URL
        def initialize(configuration, endpoint)
          @configuration = configuration
          @endpoint = endpoint
        end

        # A fresh connection belongs to exactly one attempt and is always closed.
        def call(request, response_type, operation)
          raw = request.class.encode(request)
          payload = @configuration.compression == 'gzip' ? Zlib.gzip(raw) : raw
          socket = connect(operation)
          io = socket
          if @endpoint.scheme == 'https'
            io = operation.own(OpenSSL::SSL::SSLSocket.new(socket, @configuration.tls_context))
            io.sync_close = true
            io.hostname = @endpoint.hostname
            perform(io, operation) { io.connect_nonblock(exception: false) }
            io.post_connection_check(@endpoint.hostname)
          end
          headers = { 'Host' => @endpoint.host + (@endpoint.default_port == @endpoint.port ? '' : ":#{@endpoint.port}"),
                      'Content-Type' => 'application/x-protobuf', 'Accept' => 'application/x-protobuf',
                      'User-Agent' => "beacon-ruby/#{VERSION}", 'Content-Length' => payload.bytesize.to_s, 'Connection' => 'close',
                      'Accept-Encoding' => 'gzip' }.merge(@configuration.headers)
          headers['Content-Encoding'] = 'gzip' if @configuration.compression == 'gzip'
          write(io, "POST #{@endpoint.request_uri} HTTP/1.1\r\n#{headers.map { |key, value| "#{key}: #{value}\r\n" }.join}\r\n".b + payload, operation)
          status, response_headers, body = read_response(io, operation)
          retry_after = retry_delay(response_headers['retry-after'])
          raise Failure.new(too_large: true, retry_after: retry_after) if status == 413
          raise Failure.new(retryable: true, retry_after: retry_after) if [429, 503].include?(status)
          raise Failure unless status == 200 && response_headers.fetch('content-type', '').split(';').first.to_s.strip.downcase == 'application/x-protobuf'

          encoding = response_headers['content-encoding']
          raise Failure if encoding && !%w[gzip identity].include?(encoding.downcase)

          body = inflate(body) if encoding&.downcase == 'gzip'
          operation.remaining
          [response_type.decode(body), retry_after]
        rescue IOError, SystemCallError, OpenSSL::OpenSSLError, SocketError
          operation.remaining
          raise Failure.new(retryable: true), cause: nil
        rescue Zlib::Error, Google::Protobuf::ParseError, EOFError, ArgumentError
          raise Failure, cause: nil
        ensure
          io&.close
          socket&.close unless socket&.closed?
        end

        private

        def connect(operation)
          unless @resolution
            @resolution = Queue.new
            results = @resolution
            # One unresolved OS lookup per signal bounds detached DNS threads.
            # It only returns addresses and cannot open or send on a connection.
            resolver = Thread.new do
              results << Addrinfo.getaddrinfo(@endpoint.hostname, @endpoint.port, nil, :STREAM)
            rescue StandardError
              results << nil
            end
            resolver.report_on_exception = false
          end
          addresses = loop do
            operation.remaining
            begin
              resolved = @resolution.pop(true)
              @resolution = nil
              break resolved
            rescue ThreadError
              operation.wait(0.005)
            end
          end
          raise Failure.new(retryable: true) unless addresses

          addresses.each do |address|
            operation.remaining
            socket = operation.own(Socket.new(address.afamily, address.socktype, address.protocol))
            begin
              perform(socket, operation) { socket.connect_nonblock(address, exception: false) }
              return socket
            rescue SystemCallError
              socket.close
            end
          end
          raise Failure.new(retryable: true)
        end

        def perform(io, operation)
          loop do
            operation.remaining
            result = yield
            case result
            when :wait_readable then operation.ready(io, :read)
            when :wait_writable then operation.ready(io, :write)
            else return result
            end
          end
        end

        def write(io, data, operation)
          offset = 0
          offset += perform(io, operation) { io.write_nonblock(data.byteslice(offset..), exception: false) } until offset == data.bytesize
        end

        def read_more(io, operation)
          perform(io, operation) { io.read_nonblock(8192, exception: false) }
        end

        def read_fields(io, operation, buffer, remaining)
          loop do
            raw = line(io, operation, buffer)
            remaining -= raw.bytesize + 2
            raise Failure if remaining.negative?
            return remaining if raw.empty?

            key, value = raw.split(':', 2)
            raise Failure unless /\A#{TOKEN}+\z/.match?(key) && value && /\A[\x09\x20-\x7e\x80-\xff]*\z/n.match?(value)

            yield key.downcase, value.strip
          end
        end

        def read_headers(io, operation, buffer)
          remaining = MAX_HEADER_BYTES
          (MAX_INFORMATIONAL + 1).times do
            status_line = line(io, operation, buffer)
            remaining -= status_line.bytesize + 2
            match = %r{\AHTTP/1\.[01] ([1-5][0-9]{2})(?: [\x20-\x7e]*)?\z}.match(status_line)
            raise Failure unless match && !remaining.negative?

            status = match[1].to_i
            headers = {}
            remaining = read_fields(io, operation, buffer, remaining) do |key, value|
              next unless RESPONSE_FIELDS.include?(key)
              raise Failure if headers.key?(key)

              headers[key] = value
            end
            return [status, headers] if status >= 200
            raise Failure if status == 101 || headers.key?('content-length') || headers.key?('transfer-encoding')
          end
          raise Failure
        end

        def read_response(io, operation)
          buffer = ''.b
          status, headers = read_headers(io, operation, buffer)
          raise Failure if headers.key?('content-length') && headers.key?('transfer-encoding')

          if headers['transfer-encoding']
            raise Failure unless headers['transfer-encoding'].downcase == 'chunked'

            body = read_chunked(io, operation, buffer)
          elsif headers['content-length']
            length = headers['content-length']
            raise Failure unless /\A[0-9]+\z/.match?(length) && length.to_i <= MAX_RESPONSE_BYTES

            body = exact(io, operation, buffer, length.to_i)
          else
            body = buffer
            while (chunk = read_more(io, operation))
              body << chunk
              raise Failure if body.bytesize > MAX_RESPONSE_BYTES
            end
          end
          raise Failure if body.bytesize > MAX_RESPONSE_BYTES

          [status, headers, body]
        end

        def exact(io, operation, buffer, size)
          while buffer.bytesize < size
            chunk = read_more(io, operation)
            raise EOFError unless chunk

            buffer << chunk
          end
          buffer.slice!(0, size)
        end

        def line(io, operation, buffer)
          until (offset = buffer.index("\r\n"))
            raise Failure if buffer.bytesize > MAX_HEADER_BYTES

            chunk = read_more(io, operation)
            raise EOFError unless chunk

            buffer << chunk
          end
          raise Failure if offset > MAX_HEADER_BYTES

          buffer.slice!(0, offset + 2).delete_suffix("\r\n")
        end

        TOKEN = /[!#$%&'*+.^_`|~0-9A-Za-z-]+/
        QUOTED = /"(?:[\t !#-\[\]-~\x80-\xff]|\\[\t -~\x80-\xff])*"/n
        CHUNK_SIZE = /\A[0-9a-fA-F]+(?:[ \t]*;[ \t]*#{TOKEN}(?:[ \t]*=[ \t]*(?:#{TOKEN}|#{QUOTED}))?)*\z/n

        def read_chunked(io, operation, buffer)
          result = ''.b
          loop do
            size_text = line(io, operation, buffer)
            raise Failure unless size_text.bytesize <= MAX_HEADER_BYTES && CHUNK_SIZE.match?(size_text)

            size = size_text.to_i(16)
            raise Failure if result.bytesize + size > MAX_RESPONSE_BYTES

            if size.zero?
              # Validate and discard trailers. They cannot change framing or retry decisions.
              read_fields(io, operation, buffer, MAX_HEADER_BYTES) do |key, _|
                raise Failure if FORBIDDEN_TRAILERS.include?(key)
              end

              return result
            end
            result << exact(io, operation, buffer, size)
            raise Failure unless exact(io, operation, buffer, 2) == "\r\n"
          end
        end

        def inflate(body)
          result = ''.b
          reader = Zlib::GzipReader.new(StringIO.new(body))
          loop do
            chunk = reader.read(8192)
            break if chunk.nil? || chunk.empty?

            result << chunk
            raise Failure if result.bytesize > MAX_RESPONSE_BYTES
          end
          raise Failure unless reader.unused.nil? || reader.unused.empty?

          result
        ensure
          reader&.close
        end

        def retry_delay(value)
          return 0 unless value
          return value.to_i if /\A[0-9]+\z/.match?(value)

          [Time.httpdate(value) - Time.now, 0].max
        rescue ArgumentError
          0
        end
      end
    end
  end
end
