# frozen_string_literal: true

# Copyright The OpenTelemetry Authors
#
# SPDX-License-Identifier: Apache-2.0

# Run from the driver gem using its Appraisal Gemfile. See beacon/DBM.md.
require 'opentelemetry/sdk'
require 'minitest/autorun'

DRIVER = File.basename(Dir.pwd)
require DRIVER
require "opentelemetry-instrumentation-#{DRIVER}"

ADAPTER = OpenTelemetry::Instrumentation.const_get({ 'pg' => :PG, 'mysql2' => :Mysql2, 'trilogy' => :Trilogy }.fetch(DRIVER))
EXPORTER = OpenTelemetry::SDK::Trace::Export::InMemorySpanExporter.new
OpenTelemetry::SDK.configure do |config|
  config.service_name = 'dbm-smoke'
  config.add_span_processor(OpenTelemetry::SDK::Trace::Export::SimpleSpanProcessor.new(EXPORTER))
  config.use(ADAPTER.name, db_statement: :include, propagator: 'tracecontext')
end

describe 'Beacon SQL propagation' do
  let(:pg) { DRIVER == 'pg' }
  let(:client) do
    if pg
      PG.connect(host: '127.0.0.1', port: ENV.fetch('TEST_POSTGRES_PORT', 5432), user: 'postgres', password: ENV.fetch('TEST_POSTGRES_PASSWORD'))
    else
      options = { host: '127.0.0.1', port: ENV.fetch('TEST_MYSQL_PORT', 3306).to_i, username: 'root',
                  database: 'mysql', password: ENV.fetch('TEST_MYSQL_PASSWORD') }
      DRIVER == 'mysql2' ? Mysql2::Client.new(options) : Trilogy.new(options)
    end
  end

  after { client.close }

  it 'observes direct SQL on the server and keeps the original statement in the CLIENT span' do
    sql = pg ? 'SELECT current_query(), $1::text' : 'SELECT INFO FROM information_schema.PROCESSLIST WHERE ID = CONNECTION_ID()'
    input = sql.dup
    observed = ADAPTER.with_attributes('db.system.alias' => 'orders-db') do
      if pg
        row = client.exec_params(input, ['private-bind']).first
        _(row.values.last).must_equal 'private-bind'
        row.values.first
      elsif DRIVER == 'mysql2'
        client.query(input, as: :array).first.first
      else
        client.query(input).rows.first.first
      end
    end
    _(input).must_equal sql
    span = EXPORTER.finished_spans.last
    _(span.kind).must_equal :client
    semantics = ENV.fetch('OTEL_SEMCONV_STABILITY_OPT_IN', nil) if DRIVER == 'trilogy'
    expected = case semantics
               when 'database' then { 'db.query.text' => sql }
               when 'database/dup' then { 'db.statement' => sql, 'db.query.text' => sql }
               else { 'db.statement' => sql }
               end
    _(span.attributes.slice('db.statement', 'db.query.text')).must_equal expected
    component = ENV.fetch('TEST_EXPECTED_ALIAS', 'orders-db')
    _(span.attributes['db.system.alias']).must_equal component
    if ENV.fetch('BEACON_DBM_PROPAGATION_MODE') == 'disabled'
      _(observed).must_equal sql
    else
      system = if pg
                 'postgresql'
               else
                 (client.server_info[:version].include?('MariaDB') ? 'mariadb' : 'mysql')
               end
      _(observed).must_include "db.system.name='#{system}'"
      _(observed).must_include "db.system.alias='#{component}'"
      _(observed).must_include "service.name='dbm-smoke'"
      _(observed).wont_include 'private-bind'
      if ENV.fetch('BEACON_DBM_PROPAGATION_MODE') == 'full'
        _(observed).must_include "traceparent='00-#{span.hex_trace_id}-#{span.hex_span_id}-01'"
      else
        _(observed).wont_include 'traceparent'
      end
      _(observed.scan('/*').size).must_equal 1
    end
  end

  if DRIVER != 'pg'
    it 'matches the original MySQL span system independently of the server dialect' do
      sql = 'SELECT INFO FROM information_schema.PROCESSLIST WHERE ID = CONNECTION_ID()'
      observed = DRIVER == 'mysql2' ? client.query(sql).first.values.first : client.query(sql).rows.first.first
      span = EXPORTER.finished_spans.last
      _(span.kind).must_equal :client
      semantics = ENV.fetch('OTEL_SEMCONV_STABILITY_OPT_IN', nil) if DRIVER == 'trilogy'
      systems = case semantics
                when 'database' then { 'db.system.name' => 'mysql' }
                when 'database/dup' then { 'db.system' => 'mysql', 'db.system.name' => 'mysql' }
                else { 'db.system' => 'mysql' }
                end
      _(span.attributes.slice('db.system', 'db.system.name')).must_equal systems
      component = ENV.fetch('TEST_EXPECTED_ALIAS', nil)
      _(span.attributes.slice('db.system.alias')).must_equal({ 'db.system.alias' => component }.compact)
      if ENV.fetch('BEACON_DBM_PROPAGATION_MODE') == 'disabled'
        _(observed).must_equal sql
      else
        system = client.server_info[:version].include?('MariaDB') ? 'mariadb' : 'mysql'
        _(observed).must_include "db.system.name='#{system}'"
        _(observed.scan(/db\.system\.alias='([^']*)'/).flatten).must_equal Array(component)
      end
    end
  end

  if ENV['BEACON_DBM_ALWAYS_APPEND_SQL_COMMENT'] == 'true' && ENV['BEACON_DBM_PROPAGATION_MODE'] == 'service'
    it 'keeps the marker outside a terminated line comment and skips an active comment' do
      query = pg ? 'SELECT current_query()' : 'SELECT INFO FROM information_schema.PROCESSLIST WHERE ID = CONNECTION_ID()'
      comments = pg ? ['-- note;'] : ['-- note;', '# note;']
      endings = ['', "\n"]
      comments.each do |comment|
        endings.each do |ending|
          sql = "#{query} #{comment}#{ending}"
          observed = if pg
                       client.exec(sql).first.values.first
                     elsif DRIVER == 'mysql2'
                       client.query(sql).first.values.first
                     else
                       client.query(sql).rows.first.first
                     end
          if ending.empty?
            # PROCESSLIST may strip a trailing semicolon even inside a line comment.
            _(pg ? observed : observed.delete_suffix(';')).must_equal(pg ? sql : sql.delete_suffix(';'))
          else
            _(observed).must_match(%r{\A#{Regexp.escape(sql)}/\*.*service\.name='dbm-smoke'.*\*/\z})
          end
        end
      end
    end
  end

  if DRIVER == 'pg' && ENV['BEACON_DBM_PROPAGATION_MODE'] == 'full'
    it 'appends outside the line comment when CALL requires trailing placement' do
      client.exec('CREATE PROCEDURE pg_temp.dbm_sql(INOUT sql text) LANGUAGE plpgsql AS $$ BEGIN sql := current_query(); END $$')
      sql = "CALL pg_temp.dbm_sql(NULL) -- note;\n"
      observed = client.exec(sql).first.fetch('sql')
      _(observed).must_match(%r{\A#{Regexp.escape(sql)}/\*.*traceparent='00-.*\*/\z})
    end
  end

  if ENV['BEACON_DBM_PROPAGATION_MODE'] == 'full'
    it 'sends a fresh unsampled child context under an unsampled request' do
      parent = OpenTelemetry::Trace::SpanContext.new
      observed = OpenTelemetry::Trace.with_span(OpenTelemetry::Trace.non_recording_span(parent)) do
        if pg
          client.exec('SELECT current_query()').first.values.first
        else
          sql = 'SELECT INFO FROM information_schema.PROCESSLIST WHERE ID = CONNECTION_ID()'
          DRIVER == 'mysql2' ? client.query(sql).first.values.first : client.query(sql).rows.first.first
        end
      end
      _(observed).must_match(/traceparent='00-#{parent.hex_trace_id}-[0-9a-f]{16}-00'/)
      _(observed).wont_include parent.hex_span_id
    end
  end

  if DRIVER != 'trilogy' && ENV['BEACON_DBM_PROPAGATION_MODE'] == 'full'
    it 'reuses a single prepared handle across distinct request traces' do
      sql = pg ? 'SELECT $1::int AS value' : 'SELECT ? AS value'
      input = sql.dup
      statement = pg ? client.prepare('dbm_reuse', input) : client.prepare(input)
      _(input).must_equal sql
      _(EXPORTER.finished_spans.last.attributes['db.statement']).must_equal sql
      tracer = OpenTelemetry.tracer_provider.tracer('dbm-smoke')
      ids = [11, 22].map do |value|
        tracer.in_span('request') do |span|
          result = pg ? client.exec_prepared('dbm_reuse', [value]) : statement.execute(value)
          _(result.first.fetch('value').to_i).must_equal value
          span.context.hex_trace_id
        end
      end
      _(ids.uniq.size).must_equal 2
      observed = if pg
                   client.exec("SELECT statement FROM pg_prepared_statements WHERE name = 'dbm_reuse'").first.fetch('statement')
                 else
                   client.query("SELECT argument FROM mysql.general_log WHERE thread_id = CONNECTION_ID() AND command_type = 'Prepare' ORDER BY event_time DESC LIMIT 1").first.fetch('argument')
                 end
      _(observed).must_include "service.name='dbm-smoke'"
      _(observed).wont_include 'traceparent'
      _(observed).must_include sql
    end
  end
end
