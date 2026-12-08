# frozen_string_literal: true

require 'bundler/setup'
require 'fileutils'
require 'tmpdir'
require 'json'

package = File.expand_path(ARGV.fetch(0, 'pkg/beacon-security-0.4.1.gem'))
root = File.expand_path('..', __dir__)
Dir.mktmpdir('beacon-security-install') do |directory|
  cache = File.join(directory, 'cache')
  installed = File.join(directory, 'gems')
  FileUtils.mkdir_p(cache)
  names = %w[beacon-security rack opentelemetry-sdk pg mysql2]
  specs = {}
  until names.empty?
    name = names.shift
    next if specs.key?(name)

    spec = Gem.loaded_specs.fetch(name)
    specs[name] = spec
    names.concat(spec.runtime_dependencies.map(&:name))
  end
  specs.delete('beacon-security')
  specs.each_value { |spec| FileUtils.cp(spec.cache_file, cache) }
  FileUtils.cp(package, cache)
  env = { 'GEM_HOME' => installed, 'GEM_PATH' => installed, 'RUBYLIB' => nil, 'BEACON_TEST_INSTALLED' => 'true', 'CONFIGURE_ARGS' => ENV.fetch('BUNDLE_BUILD__MYSQL2', '') }
  Bundler.with_unbundled_env do
    Dir.chdir(cache) do
      # Native database client gems are built here too; startup never runs protoc.
      args = [RbConfig.ruby, '-S', 'gem', 'install', '--local', '--no-document', '--install-dir', installed, 'beacon-security', 'rack', 'opentelemetry-sdk', 'pg', 'mysql2']
      abort 'Isolated gem install failed' unless system(env, *args)
    end
    abort 'Installed gem smoke failed' unless system(env, RbConfig.ruby, File.join(root, 'test/package_smoke.rb'))
  end
  bytes = Dir[File.join(installed, '**/*')].select { |path| File.file?(path) }.sum { |path| File.size(path) }
  native = Dir[File.join(installed, '**/*.{so,bundle}')].sum { |path| File.size(path) }
  FileUtils.mv(installed, ENV['BEACON_SMOKE_INSTALL_DIR']) if ENV['BEACON_SMOKE_INSTALL_DIR']
  puts JSON.generate(package_bytes: File.size(package), installed_bytes: bytes, native_bytes: native, gems: specs.transform_values { |spec| spec.version.to_s })
end
