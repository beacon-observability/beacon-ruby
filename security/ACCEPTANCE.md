# Security wire development acceptance

This record supersedes the legacy Logs transport acceptance for this development
branch. It does not describe the released Beacon Ruby v1.3.1 asset or publish a
new gem version. The protocol pin is
`32f53856e702a7fa215f8f8a0bbca2c246a93c4f`; wire profile
`beacon-security-proto-v1`, local JSON schema v2, fingerprint v1.

## Implemented and exercised

Local Linux x86_64 verification used isolated CRuby 3.3.10, 3.4.7 and 4.0.0.
The same pinned native protobuf 4.36.2 and grpc 1.86.0 gems loaded and executed on
all three versions. The minimum Ruby declaration remains 3.3; other operating
systems and JRuby have no runtime collection claim.

The generated bindings use grpc-tools 1.86.0 / `protoc 35.1`. Source/vector hashes,
generated hashes and tool versions are packaged in [provenance](proto/provenance.json).
Regeneration succeeds without an adjacent language/spec checkout; a deliberate
generated-code mutation fails the drift test. The installed gem contains its
bindings and proto sources and does not run/download a compiler at startup.

The test suite discovers all 33 request vectors, 11 positive and 5 invalid hash
inputs, 5 PartialSuccess vectors and 10 semantic receiver scenarios. Tests separate
proto3 parsing from semantic validity, check generated presence/oneof APIs,
integer time, required empty messages, typed Resource values and empty array slots,
Unicode, additive unknown fields, optional zero values and all four fingerprint
vectors. The test-only semantic receiver checks every scenario step from fresh
state, including duplicates, conflicts, incomplete collections, full hash and empty
replacement. It has bounded assemblies and expiry; no receiver storage ships in
the runtime gem.

Real HTTP/gRPC peers exercise both event families, compression, metadata, routes,
independent endpoints, TLS server verification and client authentication using a
leaf/intermediate chain. Tests cover partial retries without accepted-item replay,
413 splitting versus gRPC quota, bounded batches, queue saturation and suspected
priority, malformed/truncated/oversized ACKs, gzip, slow headers, TLS handshake,
absolute deadlines, cancelled DNS with no late request, backoff cancellation,
independent signals, shared shutdown budget, once-only loss accounting, and fork
restart without inherited locks. PostgreSQL 16.15 and MySQL 8.4.13 run actual
queries; no database test is silently treated as passed when skipped.

`bundle exec rake test`, the current Appraisal, YARD generation and gem build were
run locally. The expanded suite has 67 tests and over 2000 assertions with zero failures,
errors or skips; coverage exceeds 95%, above the 85% gate. CI repeats source tests,
regeneration, Appraisal and isolated installed-package smoke on 3.3/3.4/4.0. A CI
matrix declaration is not itself evidence that a remote run passed.

The installed-package smoke creates a clean GEM_HOME, installs the built gem and
only required runtime/Rack/SDK/database dependencies, and asserts no Logs SDK or
Logs exporter is present. It executes Rack observations, correlated Trace,
Security HTTP and gRPC, SBOM, PostgreSQL and MySQL. HTTP mode asserts grpc native
code is not loaded. Source and installed tests preserve local permissions and
format, original exceptions/kwargs/block results, and nested/fiber request context.

## Dependencies and measured overhead

The local development gem is approximately 48 KiB. Security and its runtime dependency closure occupy approximately 88.7 MB on disk,
including about 59.3 MB of native library files. The complete isolated smoke
installation is approximately 109 MB, including Rack, SDK and both database
clients; about 61 MB is native library files. This is the complete on-disk install,
including gem caches and native code for supplied Ruby ABIs, not resident memory
or Security-only incremental size. The graph shares protobuf with compatible
host OTLP exporters. No second protobuf runtime is vendored. grpc's native client
is installed for the required gRPC capability but loaded only for that mode.
The generator is a development dependency only.

Using the existing 10,000-request benchmark, median of three timed runs on the
same CRuby 3.3.10 host, with a separate allocation-count pass:

| Path                   | Baseline µs/request | New µs/request | Baseline allocations | New allocations |
| ---------------------- | ------------------: | -------------: | -------------------: | --------------: |
| Plain Rack lambda      |               0.090 |          0.094 |                3.000 |           3.000 |
| Disabled middleware    |               0.115 |          0.121 |                3.000 |           3.000 |
| Enabled, no sink       |               3.937 |          3.950 |               33.005 |          33.005 |
| Enabled, matching sink |              27.704 |         21.536 |              193.427 |         171.016 |

Baseline source is `469f7d36a124e3e3695c553be4d9fdfcbd3c116c`. The new default
remote mode is none; the baseline enqueues to a no-op Logs API. The reduction in
the matching case includes avoiding that no-op export path. These measurements
are not remote throughput or a production latency guarantee. Nine fresh-process
require measurements had medians 29.139 ms baseline and 40.798 ms new. The extra
startup time includes standard socket/OpenSSL transport infrastructure; no grpc
native code is loaded for HTTP. Startup/platform/native loading remain observable
costs despite the disabled hot path keeping its allocation count.

## Real DataKit and center evidence

See the [read-only owl report](../owl-reports/security-wire-2026-12-08.md) and its
[focused evidence](../owl-reports/security-wire-evidence.json). Both transports
reached local DataKit 2.20.0_iss-3465-new-proto (`f0282b8b9c`) and the `otel`
workspace. Exact finding IDs, original nanosecond times, typed attributes,
invocation span and parent chain were matched. Complete SBOM lists, including duplicates, counts,
collection/event IDs and hashes were verified separately. Initial empty queries
were retried after indexing; partial/index-missing results were not accepted as
negative evidence. The report records the absolute time window and queries.

All 33 real-receiver cases and 10 response scenarios were exercised for both
transports. The receiver still accepts and stores absent/invalid snapshot hashes.
Equal-timestamp collection metadata can remain on an earlier collection in backend
queries. Producer validation and local semantic tests remain strict. **Full
receiver/backend certification remains incomplete**, including per-step backend
scenario verification; these external gaps are not fixed by this Ruby PR.

## Repository checks and remaining scope

Ruby lint/format/source checks and Prettier pass. The repository-wide
`npm run check` is blocked by an existing MD041 heading error in unchanged
`beacon/releases/2.1.0.md`. Root spelling also reports three pre-existing words in
unchanged release/profiling files. Immutable imported vectors and generated binary
descriptor strings are excluded narrowly from rewriting/spelling/link checks;
their bytes remain covered by provenance and regeneration checks.

This evidence does not establish production transport performance, exhaustive
malformed HTTP/2 frame handling, every OS resolver failure, full Profiling/Logs/
Metrics combination testing on all runtimes, or a published release. Ruby's native
gRPC library owns HTTP/2 framing/status/decompression; the adapter bounds decoded
message size and rejects transport/parse failures. Full external-link certification
and all receiver/backend acceptance items must remain open. No CHANGELOG or
unrelated instrumentation is modified.
