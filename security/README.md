# Beacon Security for Ruby

Opt-in, bounded runtime observations for Linux CRuby 3.3+. Findings are approximate
source-to-sink correlations, **not confirmed vulnerabilities or successful attacks**.

This development source migrates Security to **`beacon.security.v1`** using
[spec commit `32f53856e702a7fa215f8f8a0bbca2c246a93c4f`](https://github.com/beacon-observability/beacon-spec/tree/32f53856e702a7fa215f8f8a0bbca2c246a93c4f).
The wire profile is `beacon-security-proto-v1`; fingerprint v1 is unchanged.
Retained local JSON uses schema v2 and `beacon-security-log-body-v1` independently.
[contract.json](contract.json) and [provenance](proto/provenance.json) identify the
exact source, vectors, generated code and generation tools.

**Beacon Ruby v1.3.1's released `beacon-security-0.4.1.gem` still uses Logs.**
A gem built from this branch has the same development version number but different
contents. Do not use the old release asset to validate these new settings. This
change does not publish a release or enable legacy Logs dual writing.

## Install and start

```ruby
gem 'beacon-security', path: '/path/to/beacon-ruby/security'
gem 'rack'
gem 'opentelemetry-sdk'
```

```ruby
require 'rack'
require 'net/http'
# Load optional pg/mysql2 clients before Security installs its hooks.
require 'opentelemetry/sdk'
require 'beacon/security'

OpenTelemetry::SDK.configure
security = Beacon::Security.start
use Beacon::Security::Middleware, runtime: security
run MyApplication
```

```sh
BEACON_SECURITY_ENABLED=true \
BEACON_SECURITY_EXPORTER_MODE=http \
BEACON_SECURITY_EXPORTER_ENDPOINT=http://127.0.0.1:9529 \
BEACON_SECURITY_SBOM_ENABLED=true \
OTEL_SERVICE_NAME=beacon-ruby-wire-validation \
OTEL_LOGS_EXPORTER=none \
bundle exec ruby examples/rack_observation.rb
```

For gRPC use mode `grpc` and an authority URL such as `http://127.0.0.1:4317`.
`https` selects verified TLS for either mode. HTTP appends `/v1/security/findings`
and `/v1/security/sbom/snapshots` to the base endpoint. Per-signal HTTP overrides
are complete URLs. A gRPC endpoint has no RPC path. Redirects are rejected.

Security does not read OTLP Logs settings, obtain a Logs logger, or flush/stop any
host provider. Neither the Logs SDK nor its exporter is required. Application
Trace, Logs, Metrics and Profiling remain separately configured. For example,
Trace may use `http://127.0.0.1:9529/otel/v1/traces` while Security uses the base
endpoint above. Service identity comes from the **same SDK Resource**; there is
no Security service-name setting. Pass `resource: sdk_resource` or its attribute
hash when the host builds its Resource separately. Resource types and empty array
positions are preserved; exporter command-line credentials are redacted.

Place Security middleware inside the host Rack server-span middleware. Findings
retain the span active at the sink invocation, including a nested child span.
`env['beacon.security.route']` may contain a static route template, never a raw URL.
Security's own connections do not use the hooked Net::HTTP path or create spans.

## Configuration

Canonical keys use `beacon.security.` plus the suffix below. `Configuration.new`
also accepts a hash of these canonical keys. The environment binding is
`BEACON_SECURITY_` plus the uppercase suffix with dots and hyphens replaced by `_`.
Security collection and disk output default to off; transport defaults to `none`.

| Canonical suffix | Default | Meaning |
| --- | --- | --- |
| `exporter.mode` | `none` | `none`, `http`, `grpc`. |
| `exporter.endpoint` | unset | Base endpoint; missing endpoints disable remote delivery. |
| `exporter.headers` | unset | Comma-separated `name=value` pairs. |
| `exporter.compression` | `gzip` | `gzip` or `none`. |
| `exporter.timeout_ms` | `10000` | Absolute per-attempt budget. |
| `exporter.tls.ca_file` | unset | Custom trusted CA bundle. |
| `exporter.tls.cert_file` | unset | Client leaf and complete intermediate PEM chain. |
| `exporter.tls.key_file` | unset | Matching client private key. |
| `exporter.retry.max_attempts` | `5` | Attempts per retryable event. |
| `exporter.retry.max_elapsed_ms` | `30000` | Total delivery budget, including waits. |
| `exporter.retry.initial_backoff_ms` | `200` | Initial bounded, jittered delay. |
| `exporter.retry.max_backoff_ms` | `10000` | Backoff ceiling; server hints still apply within elapsed budget. |
| `exporter.batch.max_events` | `1000` | Maximum findings per batch. |
| `exporter.batch.max_bytes` | `1048576` | Complete uncompressed protobuf request limit. |
| `exporter.batch.flush_interval_ms` | `5000` | Maximum batching delay. Explicit flush bypasses it. |
| `findings.exporter.enabled` | `true` | Independent finding export switch. |
| `sbom.exporter.enabled` | `true` | Independent SBOM export switch. |
| `findings.exporter.endpoint` | unset | Full HTTP URL or gRPC authority override. |
| `sbom.exporter.endpoint` | unset | Full HTTP URL or gRPC authority override. |

Headers split on commas and the first `=` before percent-decoding values:
`authorization=Bearer%20token%2Cpart+literal` retains the comma and literal `+`.
Header names are case-insensitive. Controls, malformed escapes, non-ASCII values,
binary metadata, reserved HTTP/gRPC framing headers and URL credentials are
rejected during configuration. Errors are credential-free and fail closed;
local output remains available. TLS client certificate and key must be paired.
Integer transport limits must be positive. Boolean values enable only for
case-insensitive `true`. Invalid legacy collection intervals retain their defaults.

| Additional environment variable | Default | Meaning |
| --- | --- | --- |
| `BEACON_SECURITY_ENABLED` | `false` | Enable runtime observations. |
| `BEACON_SECURITY_EXPORT_NO_EVIDENCE_ENABLED` | `false` | Include `no_evidence` before queue admission. |
| `BEACON_SECURITY_SBOM_ENABLED` | `true` | Collect activated gems. |
| `BEACON_SECURITY_SBOM_REFRESH_SECONDS` | `300` | Delay after a collection finishes. |
| `BEACON_SECURITY_SBOM_RESEND_INTERVAL_SECONDS` | `1800` | Unchanged inventory resend interval. |
| `BEACON_SECURITY_LOCAL_OUTPUT_ENABLED` | `false` | Independent local diagnostics. |
| `BEACON_SECURITY_OUTPUT` | `beacon-security-output` | Last compact JSON per process/source. |
| `BEACON_SECURITY_EVIDENCE_FILE` | unset | Optional findings JSONL, requires local output. |

## Lifecycle and delivery

Call `Beacon::Security.start` **after fork**, once per worker. The inherited
runtime checks its PID before locks, queue access or shutdown. Explicit child
start creates new queues, connections and instance identity. See the runnable
[after-fork example](examples/after_fork.rb); do not start gRPC in a parent process before fork.
Unsupported collection platforms stay disabled; codec installation does not
establish runtime observation support on JRuby or other operating systems.

`runtime.force_flush(timeout: 1)` and `runtime.shutdown(timeout: 1)` retain their
no-argument call forms. Both use one monotonic caller deadline across workers.
Flush returns true when preceding remote admissions received valid receiver
acceptance and preceding local work drained. It returns false for timeout or
loss among those admissions; it is never evidence of backend indexing or
persistent delivery. Shutdown stops admission, drains within the budget, cancels
owned sockets/RPCs/backoff, and accounts each abandoned remote record once.
Its boolean result indicates whether all workers had stopped at return.
A blocked local filesystem/sink can outlive that deadline; callers remain bounded.

Findings and SBOM have independent 1024-entry bounded queues, workers and
connections/channels. Suspected findings can evict a queued unknown/no-evidence
finding when full; in-flight records are never evicted. Normal queue overflow
drops new arrivals. Batches measure the complete uncompressed protobuf request.
Retained findings have a 65,536-byte envelope budget; optional evidence is removed
with explicit truncation before a still-oversized finding is dropped.

PartialSuccess counts and IDs must agree with the request. Accepted events leave
pending state; only explicitly retryable IDs are retried with the same timestamp,
ID and content. HTTP 429/503 and gRPC unavailable/quota/deadline failures use bounded
retry and server hints. HTTP 413 splits finding batches; gRPC quota exhaustion
never implies that a singleton is oversized. Malformed/truncated/oversized ACKs,
unexpected content types, gzip and framing failures cannot become empty success.
Responses are limited to 1 MiB compressed and decompressed, with 16 KiB HTTP headers.

Attempt and total budgets cover DNS, connect, TLS, send, headers, body and backoff.
HTTP I/O polls cancellation between operations. OS DNS itself cannot be cancelled: a
resolver thread may finish later, but it only returns addresses and cannot open
or send on a late connection. gRPC uses native deadlines and per-call cancellation.
No worker is unconditionally killed. There is no durable replay or at-least-once
promise. `runtime.stats.snapshot` exposes local counters keyed by `[signal, outcome]`,
including admission, acceptance, queue overflow, oversize, permanent rejection,
retry exhaustion, configuration errors and shutdown abandonment; policy filtering
is not loss. Diagnostics have independent queue/write-error counters.

## Local output and migration

The former `logger:` injection is removed and raises an actionable `ArgumentError`
when supplied. Configure the independent transport instead. An explicit local
`diagnostics:` object may implement `write(event)` to receive retained v2 events;
it is never an OTel logger/provider and owns no remote lifecycle.

Local files retain compact v2 log-body JSON, with `observed_at` and
`occurrence_id` omitted as before. JSONL adds an LF delimiter. New directories and
files use 0700/0600 permissions. New wire-only collection IDs and hashes do not
change this diagnostic format. Local output precedes remote delivery and works
when remote export is disabled, misconfigured or fails. It is not a durable queue
or a complete multipart archive. Old SIEM/LogRecord adapters remain local/reference
utilities and do not select the network encoding.

## Observation and SBOM coverage

Sources are bounded flat Rack query/header values, excluding authorization and
cookies. Sinks cover PG `exec`/`exec_params`/`prepare`, Mysql2 `query`/`prepare`,
Kernel `system`/`spawn`, File read/write/delete entry points, and Net::HTTP request
destination/path. Bound SQL parameter values are excluded. Original kwargs,
blocks, return values and exceptions are preserved. Late client loading needs
`Beacon::Security::Hooks.install` again. Prepends remain installed after shutdown.

Matching is substring correlation. Findings emit `unknown` with
`approximate_flow_without_policy`, declare approximate precision and incomplete
collection, and never include input values, SQL, shell text, tokens or file arguments.
Unavailable analysis explicitly maps to `unknown/analysis_unavailable`; explicitly
invalid statuses are rejected. Empty reasons are valid. Request budgets remain
64 sources, 4096 bytes per source, 65,536 total source bytes, 128 findings and 1024
observations. Body capture, sanitizer analysis, precise taint, async propagation,
streaming and additional client/platform coverage are not claimed.

SBOM scans only `Gem.loaded_specs`, at most 10,000 activated gems. First, changed,
periodically due and inventories previously rejected locally publish. Failed scans or
Linux procfs/clock failures publish nothing; a valid empty inventory is a real
replacement. `/proc/self/stat` and `CLOCK_BOOTTIME` provide process start/uptime.
Each collection has one ID and full snapshot-hash v1, unique part event IDs and
identical process/timing metadata. Multipart zero has explicit optional presence;
single-part snapshots omit part index/count. Hashing preserves optional present
empty hashes, Unicode, duplicate dependencies and unknown versions, and rejects
invalid Unicode. No synthetic artifact digest is emitted. Receivers must assemble
all parts and verify the full hash before replacing inventory.

## Verification

```sh
bundle install
bundle exec ruby script/generate.rb --check
bundle exec rake test
bundle exec appraisal install
bundle exec appraisal rake test
bundle exec rake yard
mkdir -p pkg && gem build beacon-security.gemspec --output pkg/beacon-security-0.4.1.gem
bundle exec ruby script/install_smoke.rb
```

Tests require disposable PostgreSQL/MySQL on `BEACON_TEST_PG_PORT` and
`BEACON_TEST_MYSQL_PORT`; CI supplies both. Without these variables, the two
source database tests explicitly skip; installation smoke requires both.
Use a normal MySQL client development package to build mysql2. Regeneration uses
`grpc-tools 1.86.0` / `protoc 35.1`, protobuf runtime `4.36.2` and gRPC `1.86.0`.
`--write` regenerates bindings; `--check` detects drift and verifies pinned sources.
Compilers and network downloads are never needed at application startup.
HTTP mode does not load grpc native code; gRPC's native dependency is installed
for the declared two-transport capability. The existing protobuf runtime is
shared with compatible host OTLP exporters rather than vendoring another codec.

The suite discovers all 33 shared request vectors, 11 positive/5 invalid hash
vectors, 5 PartialSuccess vectors and 10 independent semantic receiver scenarios.
The semantic receiver is test-only and bounded; it is not production storage.
See [acceptance](ACCEPTANCE.md) for measured compatibility, overhead and remaining
receiver/backend limits. To probe an explicitly configured compatible DataKit,
set `BEACON_VALIDATION_RUN` and the transport settings, then run
`ruby test/live_probe.rb` (or `python3 test/collector_smoke.py`). A transport ACK
alone does not establish backend acceptance.
