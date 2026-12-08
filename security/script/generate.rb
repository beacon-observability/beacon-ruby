# frozen_string_literal: true

require 'json'
require 'digest'
require 'tmpdir'
require 'open3'
require 'fileutils'

root = File.expand_path('..', __dir__)
provenance_path = File.join(root, 'proto/provenance.json')
provenance = JSON.parse(File.read(provenance_path))
provenance.fetch('sha256').each do |path, digest|
  abort "Pinned source drift: #{path}" unless Digest::SHA256.file(File.join(root, path)).hexdigest == digest
end
compiler = Gem.bin_path('grpc-tools', 'grpc_tools_ruby_protoc', '1.86.0')
version, status = Open3.capture2(RbConfig.ruby, compiler, '--version')
abort 'Expected grpc-tools 1.86.0 / libprotoc 35.1' unless status.success? && version.strip == 'libprotoc 35.1'
target_root = File.join(root, 'lib/beacon/security/proto')
Dir.mktmpdir('beacon-security-proto') do |directory|
  args = [RbConfig.ruby, compiler, "--proto_path=#{root}/proto", "--ruby_out=#{directory}", "--grpc_out=#{directory}", *Dir[File.join(root, 'proto/beacon/security/v1/*.proto')]]
  abort 'Protobuf generation failed' unless system(*args)
  digests = {}
  Dir[File.join(directory, '**/*.rb')].each do |path|
    relative = path.delete_prefix("#{directory}/")
    # Generated siblings ship under an isolated directory, avoiding global load-path changes.
    code = File.read(path).gsub(%r{require 'beacon/security/v1/([^']+)'}, "require_relative '\\1'")
    target = File.join(target_root, relative)
    if ARGV.include?('--write')
      FileUtils.mkdir_p(File.dirname(target))
      File.write(target, code)
    else
      abort "Generated binding drift: #{relative}" unless File.file?(target) && File.read(target) == code
    end
    digests[target.delete_prefix("#{root}/")] = Digest::SHA256.hexdigest(code)
  end
  metadata = { 'grpc-tools' => '1.86.0', 'protoc' => '35.1', 'google-protobuf' => '4.36.2', 'grpc' => '1.86.0' }
  if ARGV.include?('--write')
    provenance['toolchain'] = metadata
    provenance['generated_sha256'] = digests
    File.write(provenance_path, "#{JSON.pretty_generate(provenance)}\n")
  else
    abort 'Generated provenance drift' unless provenance['toolchain'] == metadata && provenance['generated_sha256'] == digests
  end
end
puts 'Pinned proto, vectors, generated bindings and toolchain match.'
