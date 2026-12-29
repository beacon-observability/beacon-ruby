# frozen_string_literal: true

require 'test_helper'
require 'http_peer'

class ExporterTest < Minitest::Test
  Proto = Beacon::Security::Wire::Proto
  Operation = Beacon::Security::Transport::Operation

  def setup
    @peers = []
    @runtimes = []
    @event = JSON.parse(File.read(File.join(__dir__, 'fixtures/spec/examples/finding-v2.json')))
    @event['attack_evidence'] = { 'status' => 'unknown', 'reason' => 'approximate_flow_without_policy' }
  end

  def teardown
    @runtimes.each(&:shutdown)
    @peers.each(&:close)
  end

  def test_real_runtime_batches_by_complete_request_bytes_and_event_count
    peer = peer()
    runtime = runtime(peer, 'BEACON_SECURITY_EXPORTER_BATCH_MAX_EVENTS' => '2', 'BEACON_SECURITY_EXPORTER_BATCH_MAX_BYTES' => '2000')
    5.times { |index| assert runtime.emit(@event.merge('occurrence_id' => "event-#{index}")) }
    assert runtime.force_flush(timeout: 2)
    batches = []
    batches << peer.received.pop(true) until peer.received.empty?
    assert_operator batches.size, :>=, 3
    assert_equal(5, batches.sum { |batch| batch[2].findings.size })
    assert(batches.all? { |batch| batch[2].findings.size <= 2 && batch[3] <= 2000 })
    assert_equal 5, runtime.stats.snapshot[%i[findings accepted]]
    assert_equal @event['observed_at'], Time.at(Rational(peer.receiver.findings.values.first.time_unix_nano, 1_000_000_000)).utc.iso8601(3)
  end

  def test_partial_success_retries_only_retryable_ids_and_preserves_content
    count = 0
    peer = peer do |client, response, _request, _headers|
      count += 1
      if count == 1
        response = Proto::ExportFindingsResponse.new(partial_success: Proto::PartialSuccess.new(rejected_events: 2, rejected: [
                                                                                                  Proto::RejectedEvent.new(event_id: 'retry', retryable: true), Proto::RejectedEvent.new(event_id: 'reject', retryable: false)
                                                                                                ], retry_after_ms: 1))
      end
      reply(client, response)
    end
    runtime = runtime(peer)
    %w[accepted retry reject].each { |id| runtime.emit(@event.merge('occurrence_id' => id)) }
    refute runtime.force_flush(timeout: 2)
    first = peer.received.pop(timeout: 1)[2]
    second = peer.received.pop(timeout: 1)[2]
    assert_equal %w[retry], second.findings.map(&:event_id)
    assert_equal first.findings.find { |event| event.event_id == 'retry' }, second.findings.first
    assert_equal 2, runtime.stats.snapshot[%i[findings accepted]]
    assert_equal 1, runtime.stats.snapshot[%i[findings permanent_rejection]]
  end

  def test_retry_exhaustion_and_invalid_partial_success_are_counted
    ["HTTP/1.1 503 Busy\r\nContent-Length: 0\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Type: application/x-protobuf\r\nContent-Length: 2\r\n\r\n\x0a\x02"].each_with_index do |raw, index|
      peer = peer { |client, *_| client.write(raw) }
      runtime = runtime(peer, 'BEACON_SECURITY_EXPORTER_RETRY_MAX_ATTEMPTS' => '2')
      runtime.emit(@event)
      refute runtime.force_flush(timeout: 2)
      assert_equal 1, runtime.stats.snapshot[[:findings, index.zero? ? :retry_exhausted : :permanent_rejection]]
    end
  end

  def test_split_respects_attempts_and_retry_after
    [[1, 0], [3, 60]].each do |attempts, hint|
      server = peer { |client, *_| client.write("HTTP/1.1 413 Too Large\r\nContent-Length: 0\r\nRetry-After: #{hint}\r\n\r\n") }
      agent = runtime(server, 'BEACON_SECURITY_EXPORTER_RETRY_MAX_ATTEMPTS' => attempts.to_s,
                              'BEACON_SECURITY_EXPORTER_RETRY_MAX_ELAPSED_MS' => '600')
      %w[one two].each { |id| agent.emit(@event.merge('occurrence_id' => id)) }
      refute agent.force_flush(timeout: 2)
      assert_equal 1, server.received.size
      assert_equal 2, agent.stats.snapshot[%i[findings retry_exhausted]]
    end
  end

  def test_encoding_cannot_block_shutdown_mutex
    exporter = Beacon::Security::Exporter.new(:findings, configuration(peer), Beacon::Security::Wire.context({}), Beacon::Security::Stats.new)
    entered = Queue.new
    release = Queue.new
    exporter.define_singleton_method(:bytes) do |events|
      entered << true
      release.pop(timeout: 0.5)
      super(events)
    end
    thread = Thread.new { exporter.enqueue(Proto::Finding.new) }
    assert entered.pop(timeout: 1)
    start = Operation.now
    exporter.shutdown(start + 0.01)
    assert_operator Operation.now - start, :<, 0.15
    release << true
    refute thread.value
  end

  def test_explicit_413_splits_batches_but_not_singletons
    peer = peer do |client, response, request, _|
      if request.findings.size > 1 || request.findings.first.event_id == 'too-large'
        client.write("HTTP/1.1 413 Too Large\r\nContent-Length: 0\r\n\r\n")
      else
        reply(client, response)
      end
    end
    runtime = runtime(peer)
    %w[one two too-large].each { |id| runtime.emit(@event.merge('occurrence_id' => id)) }
    refute runtime.force_flush(timeout: 2)
    assert_equal 2, runtime.stats.snapshot[%i[findings accepted]]
    assert_equal 1, runtime.stats.snapshot[%i[findings oversized]]
  end

  def test_slow_sbom_does_not_block_finding_and_shutdown_has_one_budget
    entered = Queue.new
    peer = peer do |client, response, request, _|
      if request.is_a?(Proto::PublishSbomRequest)
        entered << true
        sleep 0.3
      end
      reply(client, response)
    end
    runtime = runtime(peer, 'BEACON_SECURITY_SBOM_ENABLED' => 'true')
    assert entered.pop(timeout: 2)
    runtime.emit(@event)
    finding = runtime.instance_variable_get(:@exporters)[:findings]
    assert finding.force_flush(Operation.now + 0.2)
    assert_equal 1, runtime.stats.snapshot[%i[findings accepted]]
    start = Operation.now
    runtime.shutdown(timeout: 0.03)
    assert_operator Operation.now - start, :<, 0.15
    loss = runtime.stats.snapshot[%i[sbom shutdown_abandoned]]
    assert_equal 1, loss
    runtime.shutdown(timeout: 0.03)
    assert_equal loss, runtime.stats.snapshot[%i[sbom shutdown_abandoned]]
  end

  def test_cancel_long_retry_after_without_late_attempt
    received = Queue.new
    peer = peer do |client, *_|
      received << true
      client.write("HTTP/1.1 429 Busy\r\nRetry-After: 10\r\nContent-Length: 0\r\n\r\n")
    end
    runtime = runtime(peer, 'BEACON_SECURITY_EXPORTER_BATCH_FLUSH_INTERVAL_MS' => '1')
    runtime.emit(@event)
    assert received.pop(timeout: 1)
    runtime.shutdown(timeout: 0.03)
    sleep 0.03
    assert_empty received
    assert_equal 1, runtime.stats.snapshot[%i[findings shutdown_abandoned]]
  end

  def test_queue_bound_prioritizes_suspected_and_oversize_is_distinct
    peer = peer()
    config = configuration(peer)
    stats = Beacon::Security::Stats.new
    exporter = Beacon::Security::Exporter.new(:findings, config, Beacon::Security::Wire.context({}), stats)
    event = Beacon::Security::Wire.finding(@event)
    1024.times { assert exporter.enqueue(event) }
    refute exporter.enqueue(event)
    suspected = Proto::Finding.decode(Proto::Finding.encode(event))
    suspected.attack_evidence.status = 'suspected'
    assert exporter.enqueue(suspected)
    assert_equal 2, stats.snapshot[%i[findings queue_full]]
    oversized = Proto::Finding.decode(Proto::Finding.encode(event))
    oversized.sink.location = 'x' * 1_048_576
    refute exporter.enqueue(oversized)
    assert_equal 1, stats.snapshot[%i[findings oversized]]
    exporter.shutdown(Operation.now)
    assert_equal 1024, stats.snapshot[%i[findings shutdown_abandoned]]
    exporter.shutdown(Operation.now)
    assert_equal 1024, stats.snapshot[%i[findings shutdown_abandoned]]
  end

  def test_missing_analysis_and_invalid_status_filtering_are_explicit
    peer = peer()
    runtime = runtime(peer)
    assert runtime.emit(@event.except('attack_evidence'))
    refute runtime.emit(@event.merge('attack_evidence' => { 'status' => 'no_evidence' }))
    refute runtime.emit(@event.merge('attack_evidence' => { 'status' => 'invalid' }))
    assert runtime.force_flush(timeout: 2)
    event = peer.receiver.findings.values.first
    assert_equal 'unknown', event.attack_evidence.status
    assert_equal 'analysis_unavailable', event.attack_evidence.reason
    assert_equal 1, runtime.stats.snapshot[%i[findings invalid_event]]
    assert_equal 1, runtime.stats.snapshot[%i[findings admitted]]
  end

  def test_forked_runtime_never_waits_on_inherited_locks_and_restart_has_new_identity
    peer = peer()
    runtime = runtime(peer)
    mutex = runtime.instance_variable_get(:@mutex)
    mutex.lock
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      inherited = [runtime.enabled?, runtime.force_flush, runtime.shutdown]
      fresh = Beacon::Security.start(configuration: configuration(peer), resource: { 'service.name' => 'child' })
      writer.write(JSON.generate([inherited, fresh.instance_id != runtime.instance_id, fresh.enabled?]))
      fresh.shutdown
      writer.close
      exit! 0
    end
    writer.close
    assert reader.wait_readable(2)
    assert_equal [[false, false, true], true, true], JSON.parse(reader.read)
    Process.wait(pid)
  ensure
    mutex&.unlock
    reader&.close
    writer&.close
  end

  def test_misconfigured_remote_preserves_local_diagnostics_and_counts_loss
    local = MemoryLogger.new
    config = configuration(peer, 'BEACON_SECURITY_EXPORTER_HEADERS' => 'Authorization=private%0d%0a')
    runtime = Beacon::Security::Runtime.new(configuration: config, diagnostics: local).start
    @runtimes << runtime
    refute runtime.emit(@event)
    runtime.force_flush
    assert_equal 1, local.events.size
    assert_equal 1, runtime.stats.snapshot[%i[findings configuration_error]]
    refute_includes config.errors.join, 'private'
  end

  def test_sbom_partitioning_measures_full_protobuf_and_full_collection_hash
    peer = peer()
    runtime = runtime(peer, 'BEACON_SECURITY_EXPORTER_BATCH_MAX_BYTES' => '1000')
    dependencies = Array.new(80) { |index| { 'name' => "package-#{index}", 'version' => '1.2.3' } }
    base = runtime.envelope('beacon.security.sbom.inventory', 'beacon_security_sbom').merge('uptime_ms' => 0)
    parts = runtime.send(:inventory_parts, base, dependencies)
    assert_operator parts.size, :>, 1
    parts.each do |part|
      assert runtime.emit(part)
      assert_equal Beacon::Security::Wire.snapshot_hash(dependencies), part['snapshot_hash']
    end
    assert runtime.force_flush(timeout: 2)
    actual = peer.receiver.requests.grep(Proto::PublishSbomRequest)
    assert_equal parts.size, actual.size
    assert(actual.all? { |request| Proto::PublishSbomRequest.encode(request).bytesize <= 1000 })
    assert_predicate actual.first.snapshot, :has_part_index?
    assert_equal 0, actual.first.snapshot.part_index
    assert_predicate actual.first.snapshot, :has_uptime_ms?
    assert_equal(dependencies, peer.receiver.inventory[:dependencies].map { |dep| { 'name' => dep.name, 'version' => dep.version } })
  end

  private

  def peer(&block)
    HTTPPeer.new(&block).tap { |value| @peers << value }
  end

  def configuration(peer, values = {})
    Beacon::Security::Configuration.new({ 'BEACON_SECURITY_ENABLED' => 'true', 'BEACON_SECURITY_SBOM_ENABLED' => 'false',
                                          'BEACON_SECURITY_EXPORTER_MODE' => 'http', 'BEACON_SECURITY_EXPORTER_ENDPOINT' => "http://127.0.0.1:#{peer.port}",
                                          'BEACON_SECURITY_EXPORTER_RETRY_INITIAL_BACKOFF_MS' => '1' }.merge(values))
  end

  def runtime(peer, values = {})
    Beacon::Security::Runtime.new(configuration: configuration(peer, values), resource: { 'service.name' => 'wire-test' }).start.tap { |runtime| @runtimes << runtime }
  end

  def reply(client, response)
    body = response.class.encode(response)
    client.write("HTTP/1.1 200 OK\r\nContent-Type: application/x-protobuf\r\nContent-Length: #{body.bytesize}\r\n\r\n".b + body)
  end
end
