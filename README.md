# otel

`otel` is a [KDB-X module](https://code.kx.com/kdb-x/modules/module-framework/quickstart.html)
that adds **OpenTelemetry-compatible distributed tracing** to a q/kdb+ process mesh
(feedhandler → tickerplant → RDB/HDB, and client → gateway → backends). Spans export as
**OTLP/HTTP JSON** and land in any OTel backend — Jaeger, Grafana Tempo, SigNoz — with
correct trace / parent / span / link relationships across qIPC boundaries.

Instrumented applications load it with the framework's `use`, then call its verbs:

```q
o: use `kx.otel;
o.configure[(enlist`endpoint)!enlist "http://localhost:4318/v1/traces"];
o.enable[];                                  / light up the boundary handlers
replay: o.traced[`replay; replayImpl];       / a rich span around an expensive op
```

## Why

- **OpenTelemetry-compatible on the wire.** Spans serialize to OTLP/HTTP JSON and POST to a
  standard collector — no custom backend. W3C `traceparent` propagates across qIPC in the
  message envelope (qIPC has no header slot), so parent/child and producer/consumer **span
  links** reconstruct correctly across async fan-out and gateway hops.
- **Near-zero overhead when off — absent, not just small.** Enable/disable swaps the
  application's `.z.ps`/`.z.pg` handlers at toggle time rather than branching per message;
  disabled, the wrapper is *physically removed* from the call path and the genuine default
  handler is restored. The tick-ingest hot path pays nothing. ([benchmarks](#performance))
- **Two tiers of coverage.** Thin, uniform **boundary "teaser" spans** light up the whole
  control/query surface with zero hand-instrumentation; rich **implementation spans** opt in
  per operation via the `traced` combinator. The hot `upd` verb is excluded by a single
  symbol compare.

## Quickstart

```q
o: use `kx.otel;                                          / load the module
o.configure[`endpoint`serviceName!("http://localhost:4318/v1/traces"; "my-rdb")];

/ 1. Rich span around an expensive operation (parent taken from the ambient context):
replay: o.traced[`replay; replayImpl];                 / wrap once, at the registration site

/ 2. Or drive the span lifecycle by hand:
c: o.start[`gateway.query; o.current[]];
o.setAttribute[c; `rows; 1000];
o.end c;

/ 3. Light up the boundary handlers — every control/query message gets a thin span:
o.enable[];                                            / o.disable[] restores the default
```

**Exporting spans needs a timer, and the timer is yours.** The module sends spans when its buffer
reaches `batchMax` (512) or when something calls `drain`; it never touches `.z.ts` on its own. A quiet
process with fewer than 512 spans exports nothing until you do one of these:

```q
/ a. Call drain from the timer you already run:
.z.ts: {[x] myTimerWork x; o.drain[]};

/ b. Or let the module do it: autoDrain chains onto your .z.ts if you have one (yours runs first),
/    else installs .z.ts:{drain[]} and starts \t at flushMs (default 5000 ms) when \t is off.
o.configure[(enlist`flushMs)!enlist 1000];             / set before autoDrain to change the interval
o.autoDrain[];                                         / a second call does nothing
o.stopAutoDrain[];                                     / or o.disable[]: puts back your .z.ts and \t exactly
```

Set your own `.z.ts` *before* calling `autoDrain`: the undo restores the handler it found, so one you
set afterwards is lost on `stopAutoDrain` or `disable`.


## Documentation

- [docs/install.md](docs/install.md) — prerequisites, installing the module on the search
  path, the OTLP backend (Jaeger / Tempo), and verifying the install.
- [docs/reference.md](docs/reference.md) — the public verb reference, configuration keys, the
  propagation/wire contract, and the runtime invariants.
- [docs/otel-q-tracing-spec.md](docs/otel-q-tracing-spec.md) — the design specification: trace
  topology, sampling, context propagation, and the export pipeline.
- kx-tick-observability — metrics, traces and logs for a plain kdb+tick (`kx.tickobs`, `kx.slog`).

Hacking on the module itself? See [AGENTS.md](AGENTS.md).

## Performance

`q bench/bench.q` (representative numbers, ns/op):

| Path | Cost | Overhead |
|---|---|---|
| Tick hot path, tracing **disabled** | native dispatch | **structural zero** — wrapper not installed |
| `upd` hot verb, tracing **enabled** | ~one symbol compare | **~0.3 µs** then native baseline |
| Rich `traced` span (sampled) | full span + buffer | ~10 µs (opt-in, rare ops only) |
| Boundary teaser span | full span | ~13 µs (off by default) |

End to end through the vendored kdb+tick under tickobs (kx-tick-observability's `bench/tick-bench.sh`), the feed
path (async `.u.upd`) costs ~24 µs a message with tickobs off, with metrics, and with tracing alike. A
sync query pays ~45 µs for prom's request metrics.

The design principle (spec §10): cost lives at boundaries crossed *rarely*, never on the path
crossed *constantly*.

## Status

Pre-1.0. The skeleton, OTLP/HTTP JSON export, W3C propagation, the enable/disable hot-swap,
and the demo mesh are implemented and tested (`q tests/test.q`, `bash tests/run-otlp-test.sh`).
Collector-side tail sampling and the Grafana LGTM demo stack are implemented under `demo/lgtm/`
(`OTEL_BACKEND=lgtm`).

## License

Apache-2.0. See [LICENSE](LICENSE).
