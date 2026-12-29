# frozen_string_literal: true

# Copyright The OpenTelemetry Authors
#
# SPDX-License-Identifier: Apache-2.0

require 'json'
require 'minitest/autorun'
require 'open3'
require 'opentelemetry/sdk'

describe 'Beacon service mapping at SDK startup' do
  rules = 'postgres=Orders DB,redis=Cache,private-invalid,mysql=private-secret,mysql=conflict'
  let(:baseline) { capture(nil, nil) }

  def capture(config, mode, *args)
    env = { 'BEACON_SERVICE_MAPPING' => config, 'BEACON_DBM_PROPAGATION_MODE' => mode }
    output, log, status = Open3.capture3(env, RbConfig.ruby, 'capture.rb', *args)
    _(status.success?).must_equal true, log
    _(log.scan('BEACON_SERVICE_MAPPING').size).must_equal(config&.include?('private-invalid') ? 1 : 0)
    _(log).wont_include 'private-'
    JSON.parse(output)
  end

  it 'leaves blank configuration inert' do
    _(capture(" \t\v\r\n", nil)).must_equal baseline
  end

  operations = %w[SELECT PING]
  components = { 'postgresql' => 'Orders DB', 'redis' => 'Cache' }
  enabled = %w[service full]
  [nil, 'disabled', 'service', 'full'].each do |mode|
    it "preserves peer matches and misses with DBM #{mode || 'unset'}" do
      result = capture(rules, mode)
      spans = result.fetch('spans')
      operations.each do |operation|
        peers = spans.select { |span| span['name'].start_with?(operation) }.map { |span| span['attributes']['peer.service'] }
        _(peers).must_equal ['billing-db', nil]
      end
      connections = spans.select { |span| span['name'] == 'connect' }
      _(connections.length).must_equal 3
      failed = connections.first
      _(failed['status']).must_equal OpenTelemetry::Trace::Status::ERROR
      _((failed['attributes'] || {}).keys & %w[db.system db.system.name db.system.alias]).must_be_empty
      spans.each do |span|
        next unless span['kind'] == 'client' && span != failed

        attrs = span.fetch('attributes')
        expected = components.fetch(attrs.fetch('db.system'))
        _(attrs.delete('db.system.alias')).must_equal expected
      end
      _(spans).must_equal baseline.fetch('spans')
      if enabled.include?(mode)
        result.fetch('queries').each { |sql| _(sql).must_include "db.system.alias='Orders%20DB'" }
      else
        _(result.fetch('queries')).must_equal baseline.fetch('queries')
      end
    end
  end

  it 'installs independently of SQL instrumentation' do
    spans = capture(rules, nil, 'redis-only').fetch('spans')
    _(spans.select { |span| span['name'] == 'PING' }.map { |span| span['attributes']['db.system.alias'] }).must_equal %w[Cache Cache]
  end
end
