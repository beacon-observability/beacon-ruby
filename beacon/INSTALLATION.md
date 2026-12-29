# Beacon Ruby v1.3.4 Source Installation

This guide targets v1.3.4. Verify its GitHub Release and checksums before installing.

`v1.3.4` distributes the complete Beacon Ruby source snapshot through GitHub
Releases. It preserves official OpenTelemetry Ruby Contrib gem identities and
versions, with Core API, SDK, and exporter gems used as dependencies. It includes opt-in Security and experimental profiling gems as GitHub Release assets. This release
does not publish a `beacon-ruby` gem, an executable agent, or a zero-code preload.

Target Linux CRuby 3.3 or newer. The local trace check covers Ubuntu 24.04
x86_64 with CRuby 3.3.12. Other engines and platforms remain unqualified.

## Download and Verify

Download the five assets from the
[v1.3.4 GitHub Release](https://github.com/beacon-observability/beacon-ruby/releases/tag/v1.3.4)
into a new directory:

```sh
curl -fLO https://github.com/beacon-observability/beacon-ruby/releases/download/v1.3.4/beacon-ruby-1.3.4-source.tar.gz
curl -fLO https://github.com/beacon-observability/beacon-ruby/releases/download/v1.3.4/beacon-security-0.4.2.gem
curl -fLO https://github.com/beacon-observability/beacon-ruby/releases/download/v1.3.4/beacon-profiling-0.1.2.gem
curl -fLO https://github.com/beacon-observability/beacon-ruby/releases/download/v1.3.4/SOURCE.txt
curl -fLO https://github.com/beacon-observability/beacon-ruby/releases/download/v1.3.4/SHA256SUMS
sha256sum -c SHA256SUMS
tar -xzf beacon-ruby-1.3.4-source.tar.gz
cd beacon-ruby-1.3.4
```

`SOURCE.txt` records the exact Beacon source commit and official upstream baseline.
The archive includes source and licenses; it does not include `.git` history,
or downloaded dependencies. The Security and profiling gems are separate checksum-verified assets. Full history remains available
in the source repository. As an alternative to the archive, clone the fixed tag:

```sh
git clone --branch v1.3.4 --single-branch https://github.com/beacon-observability/beacon-ruby.git beacon-ruby-1.3.4
cd beacon-ruby-1.3.4
```

## Verify the Selected Instrumentation Path

The checked-in smoke-test Gemfile uses the base and Net::HTTP instrumentation from
this source snapshot and pins the Core SDK and OTLP exporter. Bundler's lockfile
pins the remaining dependency graph. From the extracted repository root:

```sh
cd beacon/validation
BUNDLE_FROZEN=true bundle install
docker pull otel/opentelemetry-collector-contrib:0.135.0
BUNDLE_FROZEN=true python3 collector_smoke.py
```

The harness requires Python 3 and Docker. It pins the Collector image digest,
starts temporary local HTTP and OTLP endpoints, and verifies service identity and
root/client span correlation in the Collector's output. It removes the temporary
servers, container, and trace output after the check. It uses synthetic test
traffic.

Applications integrate the OpenTelemetry gems explicitly and initialize the SDK
after loading their required libraries. The smoke-check setup demonstrates only
the selected Net::HTTP path. Refer to the component documentation before adapting
it; the imported Rails and other framework integrations are not qualified by this
release. Complete test results and limitations are in the
[source import acceptance record](validation/README.md) and
[v1.3.4 release notes](releases/1.3.4.md).

## Enable database monitoring context propagation

Use the SQL helper and driver instrumentation from this snapshot together.
Point the application's Gemfile at `helpers/sql-processor` and the matching
`instrumentation/pg`, `instrumentation/mysql2` or `instrumentation/trilogy`
directory. Upstream gems with the same versions lack these changes.

Set `BEACON_DBM_PROPAGATION_MODE=service` for static SQL comments or
`full` to include a valid database client span's `traceparent` on direct queries.
Prepared statements carry static metadata only. Restart after changing settings.
Comments can appear in database logs. Review the [driver matrix and privacy guidance](DBM.md)
before enabling propagation.

## Configure database component aliases

Use the SQL processor helper (0.5.1) and client instrumentation from this
snapshot, even for non-SQL clients. Before SDK startup, set for example:

```sh
export BEACON_SERVICE_MAPPING='postgres=orders-db,mysql=orders-sql,redis=orders-cache'
```

PG, Mysql2 and Trilogy install the processor automatically. For other supported
clients, require `opentelemetry-helpers-sql-processor` and call
`OpenTelemetry::Helpers::SqlProcessor::ServiceMapping.install` once after SDK
configuration, before handling requests. Restart and check `db.system.alias`
on exported CLIENT spans. Match the reported system (`db.system.name` first,
then `db.system`), including `mysql` for clients reporting it against MariaDB.

Mapping works independently of SQL propagation. Matching rules override manual
aliases, including in enabled DBM comments. Use non-sensitive aliases because
comments can appear in database logs. See [supported scopes and DynamoDB setup](DBM.md#database-component-aliases)
for the SDK requirements and verification limits.

## Enable Security

Security is opt-in. The gem is distributed on GitHub, not RubyGems. From the
directory containing the downloaded assets:

```sh
gem install ./beacon-security-0.4.2.gem --no-document
```

The runtime dependencies come from RubyGems. Add the installed exact version to
an application's Gemfile, or use the extracted source with
`gem 'beacon-security', path: '/absolute/path/to/beacon-ruby-1.3.4/security'`.
Require the application's clients before `Beacon::Security.start`, and add
`Beacon::Security::Middleware` inside its OTel Rack server-span middleware.
Set `BEACON_SECURITY_ENABLED=true`; local diagnostic files remain disabled.

For a synthetic check against a compatible Security Wire v1 receiver, replace
the example base URL with your receiver and run from the extracted root:

```sh
cd security
BUNDLE_FROZEN=true bundle install
BEACON_VALIDATION_RUN="ruby-wire-$(date +%s)" BEACON_SECURITY_ENABLED=true \
  BEACON_SECURITY_EXPORTER_MODE=http BEACON_SECURITY_EXPORTER_ENDPOINT=http://127.0.0.1:9529 \
  bundle exec python3 test/collector_smoke.py
```

Match the probe's finding and inventory IDs in the backend. An acknowledgement
alone does not verify storage. See [receiver limitations](../security/ACCEPTANCE.md).

This development test bundle also includes database client gems; MySQL's native
gem needs client development headers/libraries. Applications need only the runtime
gem dependencies and their own Rack/SDK/exporter/client dependencies. See the
[Security guide](../security/README.md) for complete startup and shutdown examples,
configuration, modeled sources/sinks, budgets and limits, and the
[release notes](releases/1.3.4.md) for artifact verification.
Findings use approximate substring correlation with unknown attack evidence;
they are not confirmed vulnerabilities. Runtime inventory covers activated gems.

## Enable Experimental Profiling

Install the verified GitHub asset using CRuby 3.3+ on Linux with development
headers and a C11 compiler:

```sh
gem install ./beacon-profiling-0.1.2.gem --no-document
```

Add `gem 'beacon-profiling', '= 0.1.2'` to the application's Gemfile and run
`bundle install`. Alternatively use the extracted `profiling` directory as a
Bundler `path:` dependency. Start the application after Bundler resolves its gems:

```sh
export OTEL_PROFILING_ENABLED=true
export OTEL_PROFILING_EXPORTER=http
export OTEL_PROFILING_ENDPOINT=http://127.0.0.1:9529/profiling/v1/input
export OTEL_PROFILING_TYPES=wall,cpu
export OTEL_PROFILING_MEMORY_ENABLED=true
export OTEL_PROFILING_BACKEND=beacon
export OTEL_PROFILING_HEAP_ENABLED=true
export OTEL_PROFILING_GVL_ENABLED=true
export OTEL_SERVICE_NAME=my-ruby-service
bundle exec ruby -rbeacon/profiling/auto app.rb
```

This preload enables profiling, and trace SDK setup remains explicit. Enable
multipart pprof ingestion on the HTTP receiver. Uploads combine sample types into
one pprof profile per 60-second window. Shutdown flushes a shorter tail with its
actual duration. CPU and allocation sampling share slices within each window;
wall, heap and GVL collection run alongside them. Heap bytes estimate sampled
shallow live object memory, not RSS or cumulative allocations. GVL timeline
rendering is receiver-dependent and has not been verified in the UI.

For Puma or Unicorn, follow the explicit worker lifecycle hooks in the
[profiling guide](../profiling/README.md). Do not run competing native profilers.
See [profiling acceptance](../profiling/ACCEPTANCE.md) for validation and limits.
Disable with `OTEL_PROFILING_ENABLED=false` and restart the application.

## Security output migration

Security 0.4.2 replaces remote OTLP Logs with Security Wire v1 protobuf.
Install a compatible receiver first. Keep host Logs settings separate.
Security and file output default to off. Even when enabled, remote export
defaults to `none`. Set `BEACON_SECURITY_EXPORTER_MODE` to `http` or `grpc`
and set `BEACON_SECURITY_EXPORTER_ENDPOINT` to an HTTP base URL or gRPC
authority URL. HTTP appends `/v1/security/findings` and
`/v1/security/sbom/snapshots`. Do not reuse a Logs path.
The gem requires google-protobuf 4.36.2 and grpc 1.86.0 even in HTTP mode.
Local JSON retains schema v2 and fingerprint v1 is unchanged.

## Upgrade and Rollback

Keep each version in a separate directory and retain the verified archive, gem,
`SOURCE.txt`, checksums, application Gemfile/lockfile and initialization. Review
release notes before changing source or dependency references.

To remove configured aliases, unset `BEACON_SERVICE_MAPPING` and restart.
Manual aliases can still apply. Remove any explicit mapping installer call
before switching back to v1.3.3.
To disable Beacon SQL comments, set `BEACON_DBM_PROPAGATION_MODE=disabled`
and restart. Unset the mode to restore the existing upstream propagator.
To revert the source upgrade, restore the v1.3.3 paths, Gemfile, lockfile and
initialization together, then restart and verify telemetry. Security 0.4.2 and
profiling 0.1.2 are unchanged.
