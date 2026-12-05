# frozen_string_literal: true

module Beacon
  module Security
    # Environment binding of the shared opt-in configuration contract.
    # Security and local files default to false; SBOM defaults to true.
    # Only case-insensitive true enables a boolean.
    # @see https://github.com/beacon-observability/beacon-spec
    class Configuration
      attr_reader :export_no_evidence, :enabled, :sbom_enabled, :local_output, :output, :evidence_file, :refresh_seconds, :resend_seconds

      def initialize(env = ENV)
        @export_no_evidence = boolean(env, 'BEACON_SECURITY_EXPORT_NO_EVIDENCE_ENABLED', false)
        @enabled = boolean(env, 'BEACON_SECURITY_ENABLED', false)
        @sbom_enabled = boolean(env, 'BEACON_SECURITY_SBOM_ENABLED', true)
        @local_output = boolean(env, 'BEACON_SECURITY_LOCAL_OUTPUT_ENABLED', false)
        @output = env.fetch('BEACON_SECURITY_OUTPUT', 'beacon-security-output')
        @evidence_file = env['BEACON_SECURITY_EVIDENCE_FILE']
        @refresh_seconds = positive_seconds(env['BEACON_SECURITY_SBOM_REFRESH_SECONDS'], 300)
        @resend_seconds = positive_seconds(env['BEACON_SECURITY_SBOM_RESEND_INTERVAL_SECONDS'], 1800)
      end

      private

      def positive_seconds(value, default)
        /\A[0-9]+\z/.match?(value) && value.to_i.positive? ? value.to_i : default
      end

      def boolean(env, key, default)
        return default unless env.key?(key)

        env[key].to_s.downcase == 'true'
      end
    end
  end
end
