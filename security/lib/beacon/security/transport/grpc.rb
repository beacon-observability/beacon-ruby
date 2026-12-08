# frozen_string_literal: true

require_relative 'operation'

module Beacon
  module Security
    module Transport
      # Owns an independent gRPC channel; loaded only for the grpc mode.
      class GRPC
        # @param configuration [Configuration] validated TLS, metadata and compression
        # @param endpoint [URI::HTTP] authority without RPC path
        def initialize(configuration, endpoint)
          require_relative '../proto/beacon/security/v1/export_services_pb'
          credentials = if endpoint.scheme == 'https'
                          ::GRPC::Core::ChannelCredentials.new(configuration.ca_file && File.read(configuration.ca_file),
                                                               configuration.key_file && File.read(configuration.key_file),
                                                               configuration.cert_file && File.read(configuration.cert_file))
                        else
                          :this_channel_is_insecure
                        end
          args = { 'grpc.max_receive_message_length' => 1_048_576, 'grpc.primary_user_agent' => "beacon-security-ruby/#{VERSION}",
                   'grpc.enable_retries' => 0, 'grpc.default_compression_algorithm' => configuration.compression == 'gzip' ? 2 : 0 }
          @channel = ::GRPC::Core::Channel.new("#{endpoint.host}:#{endpoint.port}", args, credentials)
          @stub = Wire::Proto::SecurityExportService::Stub.new(nil, nil, channel_override: @channel)
          @headers = configuration.headers
        end

        # Each native call has a deadline and explicit caller cancellation.
        def call(request, _response_type, operation)
          method = request.is_a?(Wire::Proto::ExportFindingsRequest) ? :export_findings : :publish_sbom
          call = @stub.public_send(method, request, metadata: @headers, deadline: Time.now + operation.remaining, return_op: true)
          operation.own(call) { call.cancel }
          response = call.execute
          operation.remaining
          [response, 0]
        rescue ::GRPC::BadStatus => e
          operation.remaining
          # RESOURCE_EXHAUSTED may be quota; never infer a size error from it.
          raise Failure.new(retryable: [4, 8, 14].include?(e.code)), cause: nil
        rescue Google::Protobuf::ParseError
          raise Failure, cause: nil
        end

        # Only this signal's channel is closed.
        def close
          @channel.close
        end
      end
    end
  end
end
