# Beacon database monitoring context propagation

Use the driver and `opentelemetry-helpers-sql-processor` **from the same Beacon
source checkout**. Upstream gems with the same version numbers do not contain
these changes. Add the matching source paths to the application's Gemfile,
require the driver and its instrumentation, and install it with the OpenTelemetry
SDK as described in each driver README.

```sh
export BEACON_DBM_PROPAGATION_MODE=full
export BEACON_DBM_ALWAYS_APPEND_SQL_COMMENT=false
```

Restart after changing either setting. Settings and SDK Resource fields are read
once at the first SQL instrumentation installation.

- `BEACON_DBM_PROPAGATION_MODE` defaults to `disabled`. `service` sends static
  metadata. `full` also sends the direct database CLIENT span's W3C traceparent,
  with flags `01` for sampled or `00` for unsampled. No valid database context
  means static metadata only. A static comment cannot identify one execution.
- `BEACON_DBM_ALWAYS_APPEND_SQL_COMMENT` defaults to `false`. Set it to `true`
  to append before a final semicolon or at the end. Default placement preserves
  leading whitespace and prepends, except for CALL, MySQL-family escape calls
  and PostgreSQL hints. PostgreSQL escape calls, existing boundary markers and
  unsafe append boundaries are skipped.
- Values ignore ASCII case and surrounding ASCII whitespace. Blank means unset.
  Invalid values warn once per setting without logging the input and use the
  default. An explicit mode overrides the existing propagator, including when
  disabled. With no mode configured, existing upstream propagation is unchanged.
  To roll back, explicitly set `disabled` and restart.

Comments carry only populated values of `db.namespace`, `db.system.alias`,
`db.system.name`, `deployment.environment.name`, `server.address`, `service.name`,
`service.version` and eligible `traceparent`. The driver supplies the target.
The SDK Resource supplies service, version and environment. Set an optional
component alias through the existing SQL context, for example
`OpenTelemetry::Instrumentation::PG.with_attributes('db.system.alias' => 'orders-db') { connection.exec('SELECT 1') }`.
This integration consumes the alias attribute and does not install a separate
service mapping processor.

**Privacy:** These comments are visible in server logs, slow query logs,
session views and digest tables. Use low-cardinality, non-sensitive metadata.
Bind values and SQL literals are never copied into the comment. Existing span
statement capture and obfuscation settings still apply to the original SQL.

## Verified source matrix

Tested on CRuby 3.3.12. Verification refers to the source tree, without a release claim.

| Server                          | Driver         | Direct execution                                              | Prepared                      |
| ------------------------------- | -------------- | ------------------------------------------------------------- | ----------------------------- |
| PostgreSQL 16.15                | pg 1.7.0       | exec, query, exec_params and instrumented sync/async variants | prepare variants, static only |
| MySQL 8.4.9 and MariaDB 11.4.14 | mysql2 0.5.7   | synchronous query                                             | prepare, static only          |
| MySQL 8.4.9 and MariaDB 11.4.14 | trilogy 2.13.1 | query, old/stable/dual semantics                              | no instrumented prepare       |

PG's async execution wrappers return the result to the caller. Split send/receive
APIs and Mysql2 asynchronous queries are outside the synchronous contract.
Prepared executions reuse the original handle; no parameters are rewritten.
The MySQL drivers identify MariaDB from the connection handshake without extra
queries. Active Record uses the underlying driver. Oracle and SQL Server have
no driver integration here. The shared formatter limits both and unknown
systems to static metadata.

## Verification

Run `bundle install` and `bundle exec rake test` in `helpers/sql-processor`.
The fixture is copied from [beacon-spec at 96826568](https://github.com/beacon-observability/beacon-spec/blob/96826568a93065c906321b1726124d141a2bcf5f/test-vectors/trace-dbm-context-propagation.json).

Use disposable loopback databases with the postgres or root test account.
Set `TEST_POSTGRES_PASSWORD` and `TEST_POSTGRES_PORT`, or `TEST_MYSQL_PASSWORD`
and `TEST_MYSQL_PORT`. For Mysql2 prepared SQL inspection, start the test
server with `--general-log=1 --log-output=TABLE`. Keep these logs isolated from
production. From each driver directory, run the following with the corresponding
Appraisal Gemfile (pg shown):

```sh
bundle install
bundle exec appraisal generate
export BUNDLE_GEMFILE=gemfiles/pg_1.7.0.gemfile
bundle install
for mode in disabled service full; do
  BEACON_DBM_PROPAGATION_MODE=$mode bundle exec ruby ../../beacon/validation/dbm_smoke.rb
done
```

Use `mysql2_0.5.7.gemfile` or `trilogy_2.13.1_stable.gemfile` for both MySQL
and MariaDB. Set `OTEL_SEMCONV_STABILITY_OPT_IN=database` or `database/dup`
to exercise Trilogy stable or dual attributes outside Rake.
