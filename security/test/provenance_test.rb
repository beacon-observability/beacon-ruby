# frozen_string_literal: true

require 'test_helper'
require 'open3'
require 'tmpdir'

class ProvenanceTest < Minitest::Test
  def test_pinned_sources_generated_bindings_and_vector_manifest_digests
    root = File.expand_path('..', __dir__)
    provenance = JSON.parse(File.read(File.join(root, 'proto/provenance.json')))
    assert_equal Beacon::Security::SPEC_COMMIT, provenance['commit']
    provenance['sha256'].merge(provenance['generated_sha256']).each do |path, digest|
      assert_equal digest, Digest::SHA256.file(File.join(root, path)).hexdigest, path
    end
    assert_equal({ 'grpc-tools' => '1.86.0', 'protoc' => '35.1', 'google-protobuf' => '4.36.2', 'grpc' => '1.86.0' }, provenance['toolchain'])
  end

  def test_regeneration_rejects_generated_drift
    root = File.expand_path('..', __dir__)
    Dir.mktmpdir do |directory|
      %w[proto script lib test/fixtures/test-vectors].each do |relative|
        target = File.join(directory, relative)
        FileUtils.mkdir_p(File.dirname(target))
        FileUtils.cp_r(File.join(root, relative), target)
      end
      generated = File.join(directory, 'lib/beacon/security/proto/beacon/security/v1/finding_pb.rb')
      File.open(generated, 'a') { |file| file.puts('# deliberate drift') }
      _output, error, status = Open3.capture3(RbConfig.ruby, File.join(directory, 'script/generate.rb'), '--check')
      refute_predicate status, :success?
      assert_includes error, 'Generated binding drift'
    end
  end
end
