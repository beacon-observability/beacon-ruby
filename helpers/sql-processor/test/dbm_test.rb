# frozen_string_literal: true

# Copyright The OpenTelemetry Authors
#
# SPDX-License-Identifier: Apache-2.0

require 'test_helper'
require 'json'
require 'opentelemetry/helpers/sql_processor/dbm'

describe OpenTelemetry::Helpers::SqlProcessor::DBM do
  # beacon-spec@96826568a93065c906321b1726124d141a2bcf5f
  vectors = JSON.parse(File.read(File.join(__dir__, 'fixtures/trace-dbm-context-propagation.json')))
  dbm = OpenTelemetry::Helpers::SqlProcessor::DBM

  vectors.fetch('config_cases').each do |test|
    it test.fetch('name') do
      output = StringIO.new
      config = dbm.new(test.fetch('env'), properties: test.fetch('properties'), logger: Logger.new(output))
      expected = test.fetch('expected')
      _(config.mode).must_equal expected.fetch('propagation_mode')
      _(config.append).must_equal expected.fetch('always_append_sql_comment')
      _(output.string.lines.size).must_equal(expected.fetch('warn_once') ? 1 : 0)
    end
  end

  vectors.fetch('format_cases').each do |test|
    it test.fetch('name') do
      attrs = test.fetch('attributes')
      config = dbm.new({ 'BEACON_DBM_PROPAGATION_MODE' => 'full' }, resource: attrs)
      _(config.comment(attrs, test['traceparent'])).must_equal test.fetch('expected_comment')
    end
  end

  vectors.fetch('sql_cases').each do |test|
    it test.fetch('name') do
      settings = test.fetch('config')
      context = test.fetch('context')
      attrs = context.fetch('attributes')
      config = dbm.new({ 'BEACON_DBM_PROPAGATION_MODE' => settings.fetch('propagation_mode'),
                         'BEACON_DBM_ALWAYS_APPEND_SQL_COMMENT' => settings.fetch('always_append_sql_comment').to_s }, resource: attrs)
      actual = config.rewrite(test.fetch('sql').freeze, attrs, traceparent: context['traceparent'],
                                                               prepared: context['statement_type'] == 'prepared',
                                                               operation: context)
      _(actual).must_equal test.fetch('expected_sql')
    end
  end

  let(:full) { dbm.new({ 'BEACON_DBM_PROPAGATION_MODE' => 'full' }) }
  let(:attrs) { { 'db.system' => ' Postgres ', 'db.query.parameter.0' => 'private-bind' } }

  it 'uses a valid non-recording CLIENT context but never the parent itself' do
    context = OpenTelemetry::Trace::SpanContext.new
    span = OpenTelemetry::Trace.non_recording_span(context)
    sql = +'SELECT $1'
    annotated = full.inject(sql, attrs, span, OpenTelemetry::Trace::SpanContext::INVALID)
    _(annotated).must_include "traceparent='00-#{context.hex_trace_id}-#{context.hex_span_id}-00'"
    _(annotated).wont_include 'private-bind'
    _(sql).must_equal 'SELECT $1'
    _(full.inject(sql, attrs, span, context)).must_equal "/*db.system.name='postgresql'*/ SELECT $1"
  end

  it 'keeps unknown engines static and checks both boundaries for duplicates' do
    trace = "00-#{'a' * 32}-#{'b' * 16}-01"
    %w[oracle mssql custom].each do |system|
      target = { 'db.system' => system }
      result = full.rewrite('SELECT 1;', target, traceparent: trace)
      _(result).wont_include 'traceparent'
      _(full.rewrite(result, target)).must_be_same_as result
      appended = full.rewrite('CALL p();', target)
      _(full.rewrite(appended, target)).must_be_same_as appended
    end
  end

  it 'skips unsafe append boundaries and handles multibyte string offsets' do
    append = dbm.new({ 'BEACON_DBM_PROPAGATION_MODE' => 'service', 'BEACON_DBM_ALWAYS_APPEND_SQL_COMMENT' => 'true' })
    ["SELECT '", 'SELECT "open', 'SELECT /*', 'SELECT $tag$open', 'SELECT $$'].each do |sql|
      _(append.rewrite(sql, attrs)).must_be_same_as sql
    end
    _(append.rewrite("SELECT '雪'; ", attrs)).must_equal "SELECT '雪' /*db.system.name='postgresql'*/; "
    _(append.rewrite('SELECT [a]]--b];', { 'db.system' => 'mssql' })).must_include 'microsoft.sql_server'
    _(append.rewrite("SELECT nq'{a''--b}';", { 'db.system' => 'oracle' })).must_include 'oracle.db'
  end

  it 'appends after terminated line comments even when the comment ends in a semicolon' do
    append = dbm.new({ 'BEACON_DBM_PROPAGATION_MODE' => 'service', 'BEACON_DBM_ALWAYS_APPEND_SQL_COMMENT' => 'true' })
    { 'postgresql' => "SELECT 1 -- note;\n", 'mysql' => "SELECT 1 # note;\r\n", 'mariadb' => "SELECT 1 -- note;\n" }.each do |system, sql|
      _(append.rewrite(sql, { 'db.system' => system })).must_equal "#{sql}/*db.system.name='#{system}'*/"
    end
    call = "CALL p() -- note;\r"
    _(full.rewrite(call, attrs)).must_equal "#{call}/*db.system.name='postgresql'*/"
  end

  it 'does not expose invalid options or fall back to upstream propagation' do
    output = StringIO.new
    config = dbm.new({ 'BEACON_DBM_PROPAGATION_MODE' => 'sensitive' }, logger: Logger.new(output))
    _(config.explicit?).must_equal true
    _(config.enabled?).must_equal false
    _(output.string).wont_include 'sensitive'
  end
end
