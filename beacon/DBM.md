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
A matching component rule takes precedence over this manual value.

**Privacy:** These comments are visible in server logs, slow query logs,
session views and digest tables. Use low-cardinality, non-sensitive metadata.
Bind values and SQL literals are never copied into the comment. Existing span
statement capture and obfuscation settings still apply to the original SQL.

## Database component aliases

Set the mapping before SDK startup and restart to change it. This feature works
with DBM unset, disabled or enabled. Use the Beacon source paths in
[the validation Gemfile](validation/service_mapping/Gemfile), including
`opentelemetry-helpers-sql-processor` 0.5.1 even for Redis alone.

```sh
export BEACON_SERVICE_MAPPING='postgres=Orders DB,redis=orders-cache,mysql=orders-sql'
```

The PG, Mysql2 and Trilogy integrations automatically install the processor
when the SDK installs the first driver. For other clients, install it once
after SDK configuration, before handling requests. For example, with Redis:

```ruby
require 'redis'
require 'opentelemetry/sdk'
require 'opentelemetry-helpers-sql-processor'
require 'opentelemetry-instrumentation-redis'

OpenTelemetry::SDK.configure do |config|
  config.use('OpenTelemetry::Instrumentation::Redis')
end
OpenTelemetry::Helpers::SqlProcessor::ServiceMapping.install
```

The installer adds a processor to the configured provider, preserving its
exporters and sampler. An unset or ASCII-blank mapping installs no processor.
The processor and DBM share one startup parse and one warning for any invalid
or conflicting entries. The warning never includes configuration values.

- Separate rules with commas and use one equals sign per rule. Trim ASCII
  whitespace (tab through carriage return and space). Ignore blank entries.
  Keys use ASCII lowercase and one system replacement from the
  [shared vectors](../helpers/sql-processor/test/fixtures/trace-db-service-mapping.json)
  and must then match `[a-z][a-z0-9._-]*`. Aliases retain case and internal
  spaces and must be nonempty and free of ASCII controls, including DEL.
  Duplicate identical rules are harmless. Conflicting aliases disable that
  key. Other valid rules remain active.
- Only CLIENT spans in the exact scopes below qualify. Take the first non-blank
  string from `db.system.name`, then `db.system`. Normalize as above and look
  up once. A match sets `db.system.alias` even over a manual alias. A miss
  leaves all attributes unchanged, including any manual alias.
- Peer rules are independent. The mapping preserves system and endpoint
  attributes, span name, Resource and trace context. When DBM emits a comment
  it encodes the same alias. For a MySQL client reporting `mysql` against
  MariaDB, configure `mysql` even though the wire comment identifies `mariadb`.
  Use non-sensitive aliases suitable for database logs.

### Supported instrumentation scopes

The seven scopes in this table have the exact prefix `OpenTelemetry::Instrumentation::`. Versions
identify the source gems reviewed here. Matching uses the full scope name.

| Scope suffix | Instrumentation version | Verification                               |
| ------------ | ----------------------- | ------------------------------------------ |
| PG           | 0.37.1                  | pg 1.7.0 including late connect attributes |
| Mysql2       | 0.34.1                  | mysql2 0.5.7                               |
| Trilogy      | 0.69.1                  | trilogy 2.13.1, old, stable and dual       |
| Redis        | 0.29.0                  | redis 5.4.1 with Redis 6.2.3               |
| Mongo        | 0.26.0                  | SDK scope test only                        |
| Dalli        | 0.30.0                  | SDK scope test only                        |
| LMDB         | 0.28.0                  | SDK scope test only                        |

Verified on CRuby 3.3.12 with SDK 1.13.1. Its `on_finishing` runs under a
non-reentrant lock and `on_finish` receives immutable attributes. The processor
wraps `finish` on eligible individual spans to read late writes before locking.
A successful PG connection reports its system after connecting. If it fails
before that write, the span has no database system and gets no alias.
SDK attribute limits still apply. Active Record internal spans, SQLite,
unlisted native driver scopes and arbitrary application tracers are outside
this list. Active Record calls can qualify via a supported underlying driver.

### DynamoDB through the AWS SDK

Use `BEACON_SERVICE_MAPPING=dynamodb=orders-db` or the equivalent key
`aws.dynamodb`. Load `opentelemetry-instrumentation-aws_sdk` 0.13.0 from this
source tree and use `config.use('OpenTelemetry::Instrumentation::AwsSdk')`
inside SDK configuration. Call
`OpenTelemetry::Helpers::SqlProcessor::ServiceMapping.install` afterwards as
in the Redis example. For V3 telemetry, pass
`telemetry_provider: Aws::Telemetry::OTelProvider.new` to the DynamoDB client.
The default no-op telemetry provider produces no spans.

Only CLIENT spans with `rpc.system=aws-api`, `rpc.service=DynamoDB` and the
following exact scope and `code.namespace` pairs qualify. The selected system
must normalize to `aws.dynamodb`. S3 and other AWS services are excluded even
when they share a scope or have a configured alias.

| Tested SDK path                | Scope                                    | Handler namespace         |
| ------------------------------ | ---------------------------------------- | ------------------------- |
| aws-sdk 2.11.632               | `OpenTelemetry::Instrumentation::AwsSdk` | `Aws::Plugins::AwsSdk`    |
| Core 3.202.0, DynamoDB 1.118.0 | `OpenTelemetry::Instrumentation::AwsSdk` | `Aws::Plugins::AwsSdk`    |
| Core 3.257.0, DynamoDB 1.175.0 | `aws.dynamodb.client`                    | `Aws::Plugins::Telemetry` |

The legacy scope reports version 0.13.0. The V3 telemetry scope reports an
empty version. These checks cover local SDK stubs with the default,
`database` and `database/dup` conventions. They do not contact AWS or test
custom telemetry providers. To repeat them in
`beacon/validation/service_mapping/aws`, use the following commands.

```sh
export AWS_EC2_METADATA_DISABLED=true
for sdk in v2 legacy telemetry; do
  export TEST_AWS_SDK=$sdk
  bundle install
  for mode in "" database database/dup; do
    OTEL_SEMCONV_STABILITY_OPT_IN="$mode" bundle exec ruby dynamodb_test.rb
  done
done
```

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

The mapping suite also runs the original 22 cases and 17 system replacements
from beacon-spec commit `60a7141`. With disposable PostgreSQL and Redis servers
on loopback, set `TEST_POSTGRES_PASSWORD`, `TEST_POSTGRES_PORT` and
`TEST_REDIS_PORT`. In `beacon/validation/service_mapping`, run `bundle install`
and `bundle exec ruby mapping_test.rb`. The test compares actual exported spans
with and without mapping using a test peer rule for just one loopback hostname.
It also checks failed connections and the comment seen by PostgreSQL.

The [DBM workflow](../.github/workflows/beacon-dbm.yml) exercises MySQL and
MariaDB with manual and configured aliases. For the driver smoke test below,
leave both mapping and `TEST_EXPECTED_ALIAS` unset for the baseline. To check
a match, set `BEACON_SERVICE_MAPPING=mysql=mapped-db,mariadb=different` and
`TEST_EXPECTED_ALIAS=mapped-db`. For a MariaDB-only rule, leave
`TEST_EXPECTED_ALIAS` unset because these clients report `mysql`.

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
