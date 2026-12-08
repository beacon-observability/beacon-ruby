# Ruby Security wire backend evidence

Validation date: 2026-12-08, Asia/Shanghai (UTC+08:00).
Final application observations occurred at 16:19:51–16:19:52.
The final checked query window was `2026-12-08T16:11:30.757+08:00`–`2026-12-08T16:21:30.757+08:00`.
Receiver probes used 16:05:00.000–16:10:26.397 on the same date and zone.
Workspace: `otel` (`wksp_e3a26806cfd1402a86258743c2ecc6c1`), default site.
Receiver: DataKit `2.20.0_iss-3465-new-proto`, commit `f0282b8b9c`.
Producer: installed `beacon-security 0.4.1` development build, CRuby 3.3.10,
spec `32f53856e702a7fa215f8f8a0bbca2c246a93c4f`.

## Application results

Both HTTP/protobuf (`127.0.0.1:9529`) and gRPC (`127.0.0.1:4317`) reached the
receiver and the center. Each run produced exactly one finding, two Trace spans
with the correct parent/child relation, and one complete activated-gem inventory.
The ordinary Trace exporter used `/otel/v1/traces` independently; Logs SDK and
Logs exporter were absent and `OTEL_LOGS_EXPORTER=none`.

Checks compared exact occurrence, instance and collection IDs; original signed
integer nanoseconds; finding/sink/request/coverage fields and value types;
invocation trace/span IDs; producer and SDK Resource identity; the full dependency
list, including duplicates, component count and independently recomputed snapshot-hash v1.
No application input value was used as a stored evidence value.

| Transport | Service                     | Finding event                          | SBOM components |
| --------- | --------------------------- | -------------------------------------- | --------------: |
| http      | `ruby-wire-http-1796717100` | `b252c816-8050-49c5-8bb2-746bf9697d42` |              43 |
| grpc      | `ruby-wire-grpc-1796717100` | `c1e9e02a-c6cb-4264-b9c4-c3dff33c666d` |              44 |

The first queries returned no rows before indexing. Repeated queries found the
expected complete results. Every query was validated using `owl.data.check_dql`
before `owl.data.query`. Finding and Trace queries used indexed service filters:
`SL::beacon_security:(*) { service = '…' } LIMIT 100` and
`T::*:(*) { service = '…' } LIMIT 100`.
SBOM used `CO::tracing_service:(*) LIMIT 1000`, followed by exact instance matching.
A service filter on CO returned `DQLFieldIndexMissing`; that partial response was
not used as evidence of missing data. Accepted evidence responses had
`success=true`, `partial=false`, sample 1, and `has_more=false`; no further page
was advertised. Credentials and unrelated query rows are excluded from this report.

## Receiver and backend limits

Both transports executed all 33 shared request cases and all 10 receiver
scenarios against fresh per-case/per-scenario process identities. Wire response
validation matched the pinned vectors **except missing/invalid snapshot hashes**.
DataKit acknowledged both invalid snapshots, and read-only CO queries found their
inventories stored with an empty or all-zero hash. This reproduces the issue's
external gap on the current receiver; Ruby's producer and test adapter reject them.

Final backend inventories retained missing-part baselines, assembled out-of-order
parts, cleared valid empty snapshots, and retained newer inventories against older
collections. Equal-timestamp duplicate/conflict scenarios can retain the earlier
collection metadata despite the same dependency content. This prevents full
backend scenario certification. Intermediate backend state was not queried after
every individual step; the local semantic receiver does verify every step.

These results establish the stated application data paths, not general receiver
certification, durable delivery, at-least-once delivery or a production release.
Receiver hash validation and equal-timestamp collection metadata require receiver/
backend changes and a subsequent complete acceptance run. No unrelated receiver
configuration, production storage, issue comments or PR comments were changed.

Final installed package SHA-256: `960bfb6369ffe2097b2868108a15bc9dbd94b4c48b1feb3d09c0e2d857943792` (49664 bytes).
