# frozen_string_literal: true

require 'bundler/setup'
require 'rack/mock'
require 'beacon/security'

# Puma's on_worker_boot hook should contain this same explicit start operation.
# Do not create a gRPC channel or start Security workers in the prefork master.
pid = fork do
  security = Beacon::Security.start
  app = Beacon::Security::Middleware.new(lambda { |_env|
    File.read(File::NULL)
    [200, {}, []]
  }, runtime: security)
  app.call(Rack::MockRequest.env_for('/?path=%2Fdev%2Fnull'))
  security.force_flush(timeout: 5)
  security.shutdown(timeout: 1)
end
Process.wait(pid)
