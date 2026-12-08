# frozen_string_literal: true

require 'uri'
require 'openssl'

module Beacon
  module Security
    # Independent Security transport configuration. Errors fail closed without exposing values.
    class Configuration
      DEFAULTS = { 'timeout_ms' => 10_000, 'retry.max_attempts' => 5, 'retry.max_elapsed_ms' => 30_000,
                   'retry.initial_backoff_ms' => 200, 'retry.max_backoff_ms' => 10_000,
                   'batch.max_events' => 1000, 'batch.max_bytes' => 1_048_576, 'batch.flush_interval_ms' => 5000 }.freeze
      SCHEMES = %w[http https].freeze
      EMPTY_PATHS = ['', '/'].freeze
      RESERVED = %w[content-type accept content-encoding content-length host user-agent connection transfer-encoding te trailer grpc-timeout grpc-encoding grpc-accept-encoding].freeze
      attr_reader :export_no_evidence, :enabled, :sbom_enabled, :local_output, :output, :evidence_file, :refresh_seconds, :resend_seconds,
                  :mode, :compression, :headers, :limits, :errors, :tls_context, :ca_file, :cert_file, :key_file

      # @param env [Hash] environment variables or canonical beacon.security.* keys
      def initialize(env = ENV)
        @env = env
        @errors = []
        @enabled = boolean?('enabled', false)
        @export_no_evidence = boolean?('export.no-evidence.enabled', false)
        @sbom_enabled = boolean?('sbom.enabled', true)
        @local_output = boolean?('local_output.enabled', false)
        @output = read('output', 'beacon-security-output')
        @evidence_file = read('evidence_file')
        @refresh_seconds = positive_seconds(read('sbom.refresh_seconds'), 300)
        @resend_seconds = positive_seconds(read('sbom.resend_interval_seconds'), 1800)
        @endpoints = {}
        configure_transport
      rescue ArgumentError, URI::InvalidURIError, OpenSSL::OpenSSLError, SystemCallError
        @errors << 'invalid Security exporter configuration'
        @endpoints = {}
      end

      # A malformed signal override only disables that signal.
      def endpoint(signal)
        @endpoints[signal]
      end

      # Whether malformed shared or signal configuration disabled this delivery path.
      def failed?(signal)
        @errors.intersect?(['invalid Security exporter configuration', "invalid Security #{signal} endpoint"])
      end

      private

      def read(key, default = nil)
        @env.fetch("beacon.security.#{key}") { @env.fetch("BEACON_SECURITY_#{key.tr('.-', '__').upcase}", default) }
      end

      def configure_transport
        @mode = read('exporter.mode', 'none')
        @compression = read('exporter.compression', 'gzip')
        raise ArgumentError unless %w[none http grpc].include?(@mode) && %w[gzip none].include?(@compression)

        @limits = DEFAULTS.to_h do |key, default|
          value = Integer(read("exporter.#{key}", default))
          raise ArgumentError unless value.positive?

          [key, value]
        end
        @headers = parse_headers(read('exporter.headers', ''))
        configure_tls
        %i[findings sbom].each do |signal|
          next unless @mode != 'none' && boolean?("#{signal}.exporter.enabled", true)

          base = read('exporter.endpoint')
          override = read("#{signal}.exporter.endpoint")
          next if (override || base).nil? || (override || base).empty?

          begin
            uri = URI.parse(override || base)
            raise ArgumentError unless SCHEMES.include?(uri.scheme) && uri.host && !uri.userinfo && !uri.query && !uri.fragment
            raise ArgumentError if @mode == 'grpc' && !EMPTY_PATHS.include?(uri.path)

            uri.path = "#{uri.path.delete_suffix('/')}#{signal == :findings ? '/v1/security/findings' : '/v1/security/sbom/snapshots'}" if @mode == 'http' && !override
            @endpoints[signal] = uri
          rescue ArgumentError, URI::InvalidURIError
            @errors << "invalid Security #{signal} endpoint"
          end
        end
      end

      def parse_headers(text)
        return {} if text.empty?

        text.split(',', -1).to_h do |pair|
          name, value = pair.split('=', 2)
          name = name.to_s.strip.downcase
          raise ArgumentError unless /\A[a-z0-9!#$%&'*+.^_`|~-]+\z/.match?(name) && value && !RESERVED.include?(name) && !name.start_with?('grpc-') && !name.end_with?('-bin')
          raise ArgumentError if /%(?![0-9a-fA-F]{2})/.match?(value)

          decoded = URI::RFC2396_PARSER.unescape(value)
          raise ArgumentError unless /\A[\x20-\x7e]*\z/.match?(decoded)

          [name, decoded]
        end
      end

      def configure_tls
        @ca_file = read('exporter.tls.ca_file')
        @cert_file = read('exporter.tls.cert_file')
        @key_file = read('exporter.tls.key_file')
        raise ArgumentError if !@cert_file.nil? != !@key_file.nil?

        @tls_context = OpenSSL::SSL::SSLContext.new
        @tls_context.set_params
        @tls_context.ca_file = @ca_file if @ca_file
        if @cert_file
          certificates = File.read(@cert_file).scan(/-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----/m).map { |pem| OpenSSL::X509::Certificate.new(pem) }
          raise ArgumentError if certificates.empty?

          @tls_context.cert = certificates.shift
          @tls_context.extra_chain_cert = certificates
          @tls_context.key = OpenSSL::PKey.read(File.read(@key_file))
          raise ArgumentError unless @tls_context.cert.check_private_key(@tls_context.key)
        end
        store = OpenSSL::X509::Store.new
        store.set_default_paths
        store.add_file(@ca_file) if @ca_file
        @tls_context.cert_store = store
      end

      def positive_seconds(value, default)
        /\A[0-9]+\z/.match?(value) && value.to_i.positive? ? value.to_i : default
      end

      def boolean?(key, default)
        read(key, default.to_s).to_s.downcase == 'true'
      end
    end
  end
end
