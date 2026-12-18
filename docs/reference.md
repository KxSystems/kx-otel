# Reference

The module is loaded with `o: use\`kx.otel` and its public surface is the `export` dictionary,
reached as `o.verb` (or `o[\`verb]`). Everything else — the context stack, the batch buffer,
the saved baseline handlers — is private to the module namespace.

A **span context** (what `start`/`current`/`snapshot` return and `inject` writes) is a
dictionary `` `traceId`spanId`sampled`tracestate `` — the propagation-safe handle to a span.

## Span lifecycle

| Verb | Signature | Description |
|---|---|---|
| `start` | `start[name; parent] → ctx` | Begin a span. `parent` is a context (child) or `()` / `o.current[]` when empty (root → head sampler decides). Pushes onto the ambient stack. Kind `internal`. |
| `startK` | `startK[name; parent; kind; attrs; links] → ctx` | As `start`, with `kind` (`` `server`client`producer`consumer`internal ``), an attribute dict, and a list of linked contexts. |
| `end` | `end[ctx] → ctx` | Stamp end time, freeze, hand to the processor (emitted only if sampled), and pop the stack. **Emission trigger** — there is no separate "log span" call. |
| `current` | `current[] → ctx` | The active span's context (top of stack), or the empty context. |
| `traced` | `traced[name; f] → fn` | Wrap `f` so each call runs inside a span named `name`, parented to the ambient context. Exception-safe (see below). Returns a **monadic** function — pass a list/dict for multiple inputs. Apply once at the registration site. |
| `withSpan` | `withSpan[ctx; f; arg] → f[arg]` | Run `f[arg]` inside an already-started span `ctx`, ending it exactly once on both the normal and the error path, re-signalling the original error. The primitive `traced` is built on. |

```q
/ combinator — the common case
replay: o.traced[`replay; replayImpl];      replay each batches

/ manual lifecycle — sub-spans, or where you need attributes mid-flight
c: o.start[`gateway.query; o.current[]];
o.setAttribute[c; `target; `both];
o.end c;
```

**Exception-safe pop is guaranteed.** `traced`/`withSpan` evaluate the body under `.Q.trp`,
so the span ends (and the stack pops) on both the normal and the signal path. A leaked frame
would mis-parent every later span until restart, so it is asserted, not trusted — see
`stackDepth` / `assertEmpty`.

## Span mutation (valid between `start` and `end`)

| Verb | Signature | Description |
|---|---|---|
| `setAttribute` | `setAttribute[ctx; key; val] → ctx` | Set an attribute (`key` a symbol). string/int/float/bool/symbol values are supported. |
| `addEvent` | `addEvent[ctx; name; attrs] → ctx` | Add a timestamped event with an attribute dict. |
| `addLink` | `addLink[ctx; linkedCtx; attrs] → ctx` | Link to another span's context (the async-update producer/consumer case). |
| `setStatus` | `setStatus[ctx; status; msg] → ctx` | Set status `` `ok `` / `` `error `` / `` `unset `` with a message. |
| `recordException` | `recordException[ctx; err; bt] → ctx` | Record an exception event (message + `.Q.sbt` backtrace). Called automatically by `traced` on error. |

Mutation verbs are **no-ops on unsampled spans** (nothing was allocated to mutate).

## Propagation & carry

| Verb | Signature | Description |
|---|---|---|
| `inject` | `inject[ctx; msg] → carrier` | Wrap an outgoing qIPC message with the context: `` (`otelmsg; traceparent; msg) ``. Returns `msg` unchanged if `ctx` is empty. |
| `extract` | `extract[carrier] → (ctx; innerMsg)` | Recover `(context; original message)`; `(emptyContext; carrier)` for an un-injected message. |
| `snapshot` | `snapshot[] → ctx` | Capture the active context as a plain value, safe to close over or stash. |
| `restore` | `restore[ctx] → ctx` | Re-establish a context as active on this thread's stack (async-reply / main-thread carry). |

`snapshot`/`restore` bridge the two seams the ambient stack can't cross: an async suspension
(stash in the pending-request entry, restore when the reply lands) and `peach` (snapshot on
the main thread, pass as the explicit `parent` to `startK` in each unit — a unit cannot mutate
the shared stack). Un-enlisted parallel work silently orphans its spans.

**Wire format.** W3C `traceparent`: `00-{32-hex trace id}-{16-hex span id}-{2-hex flags}`,
carried in the message *envelope* (qIPC has no header slot). The envelope marker is the symbol
`` `otelmsg ``.

## Toggle (enable / disable)

| Verb | Signature | Description |
|---|---|---|
| `enable` | `enable[] → 1b` | Swap the application's `.z.ps`/`.z.pg` for the module's boundary wrappers (thin teaser spans). Paid once, at toggle time — not per message. Refuses (signals) if the process is in multithreaded input mode (negative port), where the swap would not be atomic — enable before opening a negative port. Some KDB-X builds disable that mode entirely. |
| `disable` | `disable[] → 0b` | Restore the saved baseline; if there was none, restore the **genuine default** handler (`\x`), never a passthrough. Flushes the buffer. |

The boundary wrapper excludes the pathologically hot `upd` verb with a single symbol compare
straight to the baseline. When disabled, the wrapper is physically out of the call path — the
overhead is absent, not merely small.

**Coexisting with other handler-wrapping modules.** `enable` captures whatever `.z.ps`/`.z.pg`/`.z.ph`
is installed at that moment and `disable` restores exactly that. Another module that wraps handlers
the same way (for example the `prom` Prometheus exporter's `enableInstHdlr`) composes correctly as
long as the toggles nest: **last enabled, first disabled**. If `otel` is enabled first and another
module wraps over it, `o.disable[]` restores the pre-otel baseline and silently removes the outer
wrapper too. Enable `otel` last, or leave it enabled for the life of the process. Regression:
`tests/run-coexist-test.sh`.

## Exporter & configuration

| Verb | Signature | Description |
|---|---|---|
| `configure` | `configure[dict] → cfg` | Merge overrides into the config; returns the effective config. |
| `getConfig` | `getConfig[] → cfg` | The current config dictionary. |
| `flush` | `flush[] → ::` | Drain the batch buffer and POST it **synchronously** (OTLP/HTTP JSON). The durable, read-back-safe export; used by `shutdown` and `disable`. |
| `drain` | `drain[] → ::` | Drain the batch buffer and POST it **asynchronously** via `kx.kurl` (fire-and-forget; falls back to `flush` if `kx.kurl` is absent). Register this on the host timer (`.z.ts`) and it is what the size trigger calls. |
| `shutdown` | `shutdown[] → ::` | Synchronous flush on process exit so the tail isn't dropped. |
| `version` | `version[] → string` | The module version (`"X.Y.Z"`), the single source also reported as the OTLP `scope.version`. |
| `getStats` | `getStats[] → dict` | Export and health counters: `exportOk`, `exportErr`, `exportDropped`, `lastExportP`, `asyncExport`, `bufDepth`, `liveSpans`, `liveDropped`, `leaked`, `tpMalformed`, `rootSuppressed`, `stackDepth`. The scrape/alarm hook. |

Configuration keys (set via `configure`):

| Key | Default | Meaning |
|---|---|---|
| `endpoint` | `"http://localhost:4318/v1/traces"` | OTLP/HTTP JSON target. **Empty string ⇒ no-op exporter** (lifecycle without a backend). |
| `serviceName` | `"q-otel"` | `service.name` resource attribute (set one per process). |
| `batchMax` | `512` | Flush the buffer when it reaches this many spans. |
| `flushMs` | `5000` | Interval-flush hint for the host timer (register `drain` on `.z.ts`). |
| `sampleRatio` | `1f` | Head-sampling probability at trace roots (`[0,1]`). |
| `maxLive` | `100000` | Admission cap on live (started, not yet ended) recording spans; spans past the cap still push a context but record nothing, and the drop is counted in `getStats`. |
| `parentOnly` | `0b` | Record only when a sampled context was *received* — as the parent, or as a link passed at `startK` (spec §5.2/§9.3); never run the head sampler. A would-be root with neither gets a non-recording context (nesting and downstream trace-id continuity preserved), nothing is exported, and the refusal is counted as `rootSuppressed`. Set `1b` on every node that is not a designated head sampler (in the demo: RDB and HDB). |
| `trustInbound` | `0b` | Force-record a boundary span whose inbound `traceparent` is unsampled (gateway trusts upstream intent; keeps the door open for tail sampling). Roots are still head-sampled. |
| `debug` | `0b` | Emit internal `[otel]` diagnostics. |

```q
o.configure[`endpoint`serviceName`sampleRatio!("http://collector:4318/v1/traces"; "gateway"; 0.1)];
```

## Canary

| Verb | Signature | Description |
|---|---|---|
| `stackDepth` | `stackDepth[] → n` | Active frame count — should be 0 at boundary-handler entry. |
| `assertEmpty` | `assertEmpty[] → ::` | Warn (to stderr) if the stack is non-empty at entry — a leaked-frame canary. |

## Runtime invariants (assert, don't trust to discipline)

These fail silently, so they carry runtime guards (spec §9):

1. **Exception-safe pop** — every `start` has a matching `end` on the normal and signal paths.
2. **Disable restores the genuine default handler**, never a passthrough (a passthrough imposes
   a permanent interpreted-dispatch tax with tracing "off").
3. **Exactly two head samplers** (tickerplant + gateway); every other node is parent-only.
4. **TP inbound** — the tickerplant's only traced inbound is the replay/control path; feed
   traffic is never traced.

## Output values

- **Span kinds** → OTLP: `unspecified`=0, `internal`=1, `server`=2, `client`=3, `producer`=4,
  `consumer`=5.
- **Status codes** → OTLP: `unset`=0, `ok`=1, `error`=2.
- **trace/span ids** are lowercase hex strings; **timestamps** are unix-nanos strings (no JSON
  float-precision loss); **int attributes** serialize as strings (OTLP requirement).
