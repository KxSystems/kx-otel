# OpenTelemetry Tracing for q/kdb+ — Design Specification

**Status:** Draft v0.2 — for handoff to an implementation agent
**Scope:** A **KDB-X module** (`otel`) providing OpenTelemetry-compatible distributed tracing across a q/kdb+ process mesh (feedhandler → tickerplant → RDB/HDB, and client → gateway → backends). The module is loaded into the applications to be instrumented via `use`, exposing its public interface through the framework `export` variable.
**Audience:** A strong coding agent implementing the module in q against the KDB-X module framework, plus the architect reviewing the design.
**Reference:** KDB-X Module Framework — https://code.kx.com/kdb-x/modules/module-framework/quickstart.html

---

## 1. Purpose

Provide distributed tracing for a q/kdb+ mesh that is:

- **OpenTelemetry-compatible** on the wire — spans export as OTLP and land in any OTel backend (Tempo, Jaeger, etc.) with correct trace/parent/span relationships.
- **Effectively free on the hot path when disabled** — the tick-ingest path should pay no meaningful per-message cost when tracing is off, and as little as possible even when on.
- **Rich where it matters, by opt-in** — expensive, individually interesting operations (replays, gateway queries) carry detailed spans; the long tail of cheap operations does not.

The performance goal is "no per-message overhead the hot path can't absorb," not a literal zero-instruction guarantee. The design pursues that by **pushing all cost onto rare events and keeping the common event structurally incapable of paying** — see §10.

---

## 2. Goals

1. Correct W3C Trace Context propagation across q IPC boundaries, including the cases qIPC makes awkward (async fan-out, deferred-response gateways).
2. Span lifecycle, sampling, and export semantics that match OpenTelemetry closely enough to reuse standard collectors and backends unchanged.
3. A runtime on/off toggle whose disabled state restores the process to its native (uninstrumented) dispatch cost, not merely a cheaper-but-present overhead.
4. Two tiers of coverage:
   - **Boundary "teaser" spans** — thin, uniform, low-cardinality auto-spans across the control/query surface, off by default, to demonstrate value with zero hand-instrumentation.
   - **Implementation spans** — rich, opt-in spans on selected operations via a wrapping combinator.
5. Context propagation that works through arbitrary call depth without polluting every function signature, with explicit, documented fallbacks where ambient context cannot reach.

## 3. Non-goals

- Metrics and logs pillars. This spec is tracing only. (Metrics may already be served via existing Prometheus endpoints; out of scope here.)
- Auto-instrumentation by namespace monkey-patching as a default. It is permitted only as an opt-in debug mode (§7.4).
- Tail sampling on the tickerplant update path. Explicitly forfeited (§5).
- gRPC OTLP transport. HTTP/JSON only (§8).

---

## 4. Background constraints (the agent must respect these)

### 4.1 qIPC has no header slot
The qIPC frame is a fixed 8-byte header (endianness, message type, compression flag, length) followed immediately by the serialized payload. There is **no extensible metadata section** and the reserved bytes are owned by kdb+. Trace context therefore **cannot** ride the protocol header. It rides the **message envelope** (the payload). A W3C `traceparent` is ~55 chars; carrying it as a string/symbol in the envelope is negligible against the ~2 KB IPC compression threshold.

### 4.2 Single-threaded main loop is load-bearing
The single-threaded main loop is what makes two core mechanisms safe:
- The ambient context stack (§6) is unambiguous — one active call chain, one stack.
- The handler hot-swap (§7.3) reassigns a global between messages with no torn state.

Both guarantees are **void under multithreaded input** (negative port / `m` mode) and under `peach`. Wherever those appear, the explicit-context fallbacks (§6.3, §6.4) are mandatory, not optional.

### 4.3 Defining a `.z` handler has a cost
Defining `.z.ps`/`.z.pg` **at all** opts the relevant message class off kdb's native C dispatch onto the interpreted-handler path. This means the disabled state must restore the *genuine default handler* (e.g. `\x .z.ps`), **never** install a passthrough like `{value x}`, which would impose a permanent interpreted-dispatch tax that no profiler will obviously attribute. This is a guardrail, not a preference — see §9.

### 4.4 The deliverable is a KDB-X module
The library ships as a KDB-X module named `kx.otel`, consumed by instrumented applications as `o:use\`kx.otel`, after which they call `o.start`, `o.traced`, `o.enable`, etc. This is not cosmetic — the framework's namespace and loading rules drive several concrete design constraints the agent must follow:

- **Public interface via `export`.** The module's last act is to define `export` — a dictionary of its public verbs (lifecycle + combinator, the span mutators, `inject`/`extract`/`snapshot`/`restore`, `enable`/`disable`, the opt-in export timer `autoDrain`/`stopAutoDrain`, `configure`/`getConfig`/`getStats`, and the exporter verbs `flush`/`drain`/`shutdown`; full surface in §8). `export` is a **reserved framework name**: the module must not use `export` for anything else, which in particular means the OTLP exporter function is named **`flush`/`emit`**, never `export` (see §8.4).
- **Private state lives in the module namespace, not in `.otel.*` globals.** On load the framework switches the current namespace to a module-private one. The context stack, the batch buffer, the enabled flag, the saved baseline handlers, and the exporter config are all **private** module-namespace variables — invisible and inaccessible to the application. Throughout this spec, where earlier drafts wrote `.otel.ctx`, `.otel.enabled`, etc., read "a module-private variable." The `.otel.*` notation survives only as shorthand for the reader.
- **Mutable config is reached through getter/setter verbs, never directly.** A variable placed in `export` is copied to the caller, not shared by reference. So the enabled flag and exporter endpoint are exposed only as functions: `enable`/`disable` (the toggle, §7.3) and `configure`/`getConfig`. This aligns with the toggle-as-control-verb design rather than fighting it.
- **Handlers install by plain global assignment** — `.z.ps: wrapPs`, `.z.pg: wrapPg`, `.z.ph: wrapPh` — **not** via `.z.M`/`.z.m`. They are not needed (and were absent on the q 2026.05.01 build the module was first written against; current KDB-X provides them): an exported module lambda **retains its module namespace when assigned to a `.z` global**, so the installed wrapper reaches module-private state (saved baseline, stack, config) directly while running on the application's main loop. (Writing `.z.ps:.z.M.wrapPs` would silently bind `.z.ps` to the *symbol* `` `..wrapPs `` and `'length` at first dispatch — a booby-trap; don't.) The periodic batch export registers the same way: `.z.ts: {drain[]}` on the application timer (§8.4).
- **`use` inside `peach` is restricted.** A function running under `peach` **cannot load a new module**, though it may retrieve one already loaded and cached. Consequence for §6.4: the `otel` module must be loaded **before** any parallel section; parallel units may call already-cached module verbs (e.g. `snapshot`/`restore`) but the module cannot be first-loaded inside the fan-out.
- **Reserved-word check on verb names.** Names clashing with q reserved words (`get`, `log`, `parse`, `over`, …) throw `'assign`/`'match` as bare module names or params, and the module deliberately does not rely on the `.z.m`-prefix escape (§4.4). None of the current verb names collide, but if the surface grows a clashing verb should simply be **renamed** (a `log` verb, for instance, becomes `logEvent`).
- **Packaging & search path.** Ship as `kx/otel/init.q` (optionally split into `kx/otel/context.q`, `kx/otel/export.q`, `kx/otel/handlers.q` and loaded via module-relative `\l ::context.q`), installed on `$QHOME/mod` or any path on `QPATH` / `.Q.m.SP`. Globals assigned inside the module's own functions use `::` (not `:`) so they resolve against the module namespace.
- **Reconcile with existing KX surfaces (findings).**
  - **Product Telemetry is *not* related.** The KDB-X "Telemetry" surface is opt-in product/usage analytics uploaded to KX, toggled by the `KX_UPLOAD_TELEMETRY` environment variable — vendor diagnostics, not application observability. No functional overlap and not a reuse target. The only caution is lexical: avoid marketing this module as "telemetry" to operators, since the word is already claimed for the analytics opt-in.
  - **Logging integration — the open-source module is deliberately basic.** Confirmed against the repo (github.com/KxSystems/logging, v1.0.0, essentially a single `log.q`): KX describes it as aimed at new users, since advanced stacks roll their own. Its real feature set is modest — severity levels (trace→fatal), sinks (STDOUT/ERR, file handles, qIPC, or a `(handle; function)` pair whose function receives `[handle; message]`), formats (`basic` / `syslog` / `raw`) and user format templates over `$` placeholders (`.z` values, level, message), and printf-style message variables. **There is no JSON format** in 1.0.0 (its README's "json" is wrong; the reference only suggests `raw` plus `.j.j`), and templates cannot carry per-record fields. It has **no correlators and no per-component routing.** Those belong to **QLog (`.com_kx_log`)**, the separate, richer kdb Insights logging library — which this module is *not*, despite the code.kx.com overview borrowing QLog's description. Do **not** design against QLog features (setCorrelator/setRouting/cloud agents) when targeting the open-source module; verify against whichever logger the deployment actually uses.
- **Trace–log correlation is still achievable, the simple way (second pass, not skeleton).** Emit the active `trace_id` / `span_id` (from `current[]`) as ordinary structured fields on log records, written as JSON by a sink function (verified against `kx.log` 1.0.0; see `docs/design/tick-observability.md`, Logging layer); any OTLP-aware backend links logs to traces off those field names. There is no native correlator to wire into and none is needed. Treat the logger as a peer that *consumes* trace ids, not as a transport or routing layer to reuse — the `otel` module owns its own OTLP export regardless. (If a deployment instead runs QLog, its `setCorrelator` is the nicer hook, but that's a deployment-specific bonus, not a design dependency.)

---

## 5. Trace topology and sampling

Span semantics key off **message semantics**, never process role. The same process (e.g. an RDB) fields async updates via `.z.ps` and sync queries via `.z.pg`, and these get different span treatment.

### 5.1 Message classes

| Class | Handler | Parenting | Span kind |
|---|---|---|---|
| **Sync query** | `.z.pg` | Clean parent–child (response closes the loop) | server / client |
| **HTTP request** (curl / browser / any HTTP client) | `.z.ph` | ParentBased — reads an inbound `traceparent` **header**, not the envelope; parents-or-roots | server |
| **Async update** (TP→RDB `upd`) | `.z.ps` | **Span link**, not child — producer span is closed before consumer runs | producer / consumer |
| **Async query / deferred response** (gateway fan-out) | `.z.pg` in, `.z.ps` reply | Parent–child, **reconstructed via request id** held in pending-request state | server / client |

The deferred-response case is the hard one: the gateway accepts a sync client query, fans out async to backends (so it doesn't block), holds the client handle in a pending-request table keyed by a request id, matches the async reply to that id, then returns sync to the client. Trace context must survive **two async hops** — it lives in the pending-request entry and rides both the outbound request envelope and the async reply, stitched by request id. Parent–child is recoverable here precisely because that correlation id already exists.

**Cross-language / cross-transport propagation.** A qIPC client (q, PyKX, Java, …) joins by sending the trace context in the **message envelope** — the tagged `` (`otelmsg; traceparent; msg) `` 3-list (§4.1) — which `extract` reads. An HTTP client (curl, a browser, any OTel-instrumented HTTP caller) joins via the standard **`traceparent` header**, which `wrapPh` reads from `.z.ph`'s header dict. Either carrier parents the server span; no client needs q-specific knowledge beyond which carrier its transport uses. Regression: `tests/run-join-test.sh` (q), `run-pyjoin-test.sh` (PyKX), `run-http-test.sh` (curl).

### 5.2 Head sampling — exactly two roots

There are **exactly two head samplers** in the mesh: the **tickerplant** and the **gateway**. Every other node is **parent-only**: it records iff it received `sampled=1`, reducing its hot-path decision to a single field-presence/flag check. If any downstream node is allowed its own root sampler, a disabled gateway would fail to suppress it — so the parent-only invariant must be enforced in configuration: **`configure` key `parentOnly` (boolean, default `0b`)**. With `parentOnly=1b` the node records iff it *received* `sampled=1` — as a parent, **or as a span link passed at `startK`** (the async-update consumer of §5.1 is a new root linked to the producer, and the producer's flag is what it received; pass the link at start, not via a later `addLink`, because the sampling decision is made at start). It never runs its own head sampler: a would-be root with no sampled parent or link still gets a (non-recording) context so nesting and downstream continuity hold, nothing is buffered or exported, and the refusal is counted as `rootSuppressed` in `getStats`. `trustInbound` still applies at the boundary wrappers. Only the TP and the gateway run with `parentOnly=0b`; the demo RDB/HDB set it to `1b`. Pinned by `tests/test.q` ("parentOnly: …").

- **Tickerplant, update path:** unconditional root, head-only. There is structurally never an upstream parent (a feedhandler reads a vendor/exchange feed with no trace context; rooting a trace *per market-data event* is the exact pathology head sampling exists to prevent). The TP update path therefore runs a **bare root sampler with no parent-extraction step** — it does not even pay to check for an inbound `traceparent` it will never receive. Feedhandler→TP carries no tracing vocabulary at all.
- **Tickerplant, replay/control path:** traced and opt-in. Low volume, individually expensive and interesting. Root by default (operator/tool, usually uninstrumented); ParentBased for that verb only if the requester is itself instrumented and may pass a `traceparent`.
- **Gateway:** `ParentBased` with root fallback — honors an inbound client `traceparent` if present, roots otherwise. (The OTel SDK default.) The optional **`trustInbound`** knob (§13.6) overrides this for *inbound-parented* spans only: when set, a boundary span that extracted a real `traceparent` is force-sampled regardless of the inbound sampled flag — the gateway trusts the upstream's intent to be traced and keeps the door open for tail sampling. A root (no inbound context) still goes through the head sampler, so `trustInbound` never turns the gateway into an unconditional root sampler.

### 5.3 Injection strategy differs by root

- **TP update path:** **inject nothing.** Head-only; accepts forfeiting tail sampling on this path. Justified by per-tick volume — even a 55-char allocation per message is worth avoiding.
- **Gateway:** **inject `traceparent` with the sampled flag set/cleared** (trace-flags bit 0), even when not sampling, to keep the trace id continuous and leave the door open for **tail sampling** (keep-the-error-traces, decided after the fact). Tail enablement on the gateway is optional/configurable.

---

## 6. Context propagation at depth

This is the general tracing problem, not a kdb one. Every runtime solves it one of two ways — explicit threading (Go's `context` arg: always works, pollutes signatures) or ambient current-context (thread-locals / `AsyncLocal` / `contextvars`: clean, breaks at one seam). The chosen model is the standard hybrid, spelled in q.

### 6.1 Ambient current-context stack (synchronous depth)
A **module-private** stack (the variable lives in the module namespace per §4.4, not as an `.otel.*` global — `.otel.ctx` below is shorthand for it). The combinator (§7.1) **pushes** on span start (parent = current top) and **pops** on span end. A span created at any depth reads top-of-stack for its parent and never sees a parameter. **Uninstrumented intermediate frames are transparent** — a wrapped function N levels down parents to the nearest *enclosing wrapped* span regardless of how many uninstrumented helpers sit between, because none touched the stack. Single-threading licenses the single unambiguous stack.

### 6.2 Exception-safe pop is non-negotiable
A leaked frame poisons a **global** that survives the handler return and silently mis-parents (or dangles) every subsequent span across messages, until restart — invisible when broken. Therefore:
- Span body evaluation runs under `.Q.trp[f;arg;handler]` (trap **with** backtrace, which also feeds `recordException` for free) — or `@[f;arg;handler]` if the backtrace isn't wanted.
- **Every push has a matching pop on both the normal and the signal path.**
- Assert the stack is empty at handler entry as a cheap corruption canary.

### 6.3 Async seams require explicit carry
The ambient stack unwinds at handler return; it cannot survive an async suspension (the deferred-response pattern's reply lands in a different handler invocation). Across that seam, **stash the context into the pending-request entry keyed by request id and restore it when the reply arrives.** This is the same table and id the deferred pattern already requires, so it costs nothing new architecturally.

### 6.4 `peach` / parallel execution requires explicit carry
Secondary threads cannot mutate globals (including module-private globals), and the single-stack assumption is gone under parallelism. They also cannot open or use sockets (`'nosocket`) or run `system` commands (`'sys`), so a `peach` unit can never make a traced downstream IPC hop itself: fetch on the main thread under ordinary spans, then fan out the compute (the demo's `-pscan` does exactly this). Any traced work under `peach` must **snapshot top-of-stack on the main thread before fan-out, close over it, and have each parallel unit start its span from the snapshot** rather than reading the (inaccessible, shared) global. Same applies under multithreaded input handling. Module constraint (§4.4): the `otel` module must already be loaded before the parallel section — a `peach` unit may call the already-cached `snapshot`/`restore` verbs but cannot `use`-load the module for the first time inside the fan-out.

> **Scope statement:** the ambient stack covers *main-thread synchronous call chains* — most of the depth. The async seam and `peach` are the two places it provably cannot reach, and both are bridged explicitly. This is the exact line Go and Java draw; it is not a kdb compromise.

---

## 7. The two coverage tiers

### 7.1 Implementation spans — the `traced` combinator
`traced` is a public export (§8). Rich spans live in the operations and opt themselves in, applied as a function transform at the **registration site** so the implementation stays clean. The sketch below is written in module-local style — `start`, `current`, `status`, `recordException`, `end` are module-namespace functions (the same ones surfaced via `export`), not `.otel.*` globals:

```q
/ inside the otel module namespace
traced:{[nm;f] {[nm;f;a]
  s:start[nm; current[]];                     / parent from ambient ctx, or root
  r:.Q.trp[f; a; {[s;bt;e] status[s;`err;e];  / error path: status + backtrace
                  recordException[s;e;bt];
                  end s; 'e}[s]];
  end s; r }[nm;f]}

/ in user/application code, after  o:use`kx.otel
replay: o.traced[`replay; replayImpl]         / wrap once at registration
```

Apply only to the handful of expensive/interesting operations. Documented costs:
- The span sees only the wrapped function's scope. If rich metadata lives in the IPC envelope, instrument **one level out** (where the envelope is still visible) or thread context in.
- Sub-span granularity inside an operation still requires manual `start`/`end` calls in the body. This is the irreducible auto/manual line.

**Why span creation does not live in a verb switch:** a per-verb sampling/attribute decision is impossible at the limit — the right decision depends on *arguments* (a one-partition replay vs a six-month rescan are the same verb, wildly different cost), so a `.z.ps` verb switch would have to absorb every operation's semantics. Span-worthiness is therefore a property of *which functions were written to instrument themselves*, decided at registration, not a runtime branch. `upd` contains no `start` call, so its hot path has nothing to skip and no decision to evaluate.

### 7.2 Boundary "teaser" spans
Thin, uniform, low-cardinality auto-spans at the boundary handlers (`.z.pg`, `.z.ps`) covering the control/query surface: operation name + duration, with the verb as an **attribute, not a branch**. Off by default. Flipping the toggle lights up the entire control surface with nobody having hand-instrumented anything — that's the hook. The pitch: boundary spans sell the potential, implementation spans (§7.1) deliver the detail.

### 7.3 Enable/disable by handler hot-swap, not by branch
"Off by default, near-zero when off" must **not** be an `if[enabled; …]` guard inside the handler — that's a state read + branch on every message. Instead, the public `enable`/`disable` verbs **swap the application's handler at toggle time**. The wrapper is a module-namespace function installed into the application's global `.z.ps`; it reaches module-private state (saved baseline, stack, config) because module references survive into the application context (§4.4):

```q
/ enable (module verb):
/   capture the app's current handler into a module-private slot,
/   recording whether it was user-defined or the genuine default;
/   then install the module wrapper as the global handler.
basePs:: $[`ps in key `.z; .z.ps; (::)];      / module-private; (::) marks "was default"
.z.ps: wrapPs;                                 / plain assignment — the module lambda keeps its namespace (§4.4)

/ disable (module verb):
/   if baseline was the default → \x .z.ps  (back on the C fast path, §4.3)
/   else                       → restore the saved user handler
```

Disabled overhead over baseline is **absent, not small** — the wrapper is physically out of the call path. The toggle pays once; messages pay never. Single-threading makes the swap safe (reassignment between messages, no torn state). **Caveat:** under multithreaded input, `.z.ps` can run concurrently and the swap loses that guarantee — the toggle must then quiesce or accept a brief inconsistent window. Some builds disable the mode entirely (`-port disabled`); where it exists, `enable[]` refuses to swap while `system"p"` is negative — enable first, then open the negative port (§11/A2).

Even when **enabled**, the boundary wrapper excludes the one pathologically hot verb (`upd`) with a single symbol compare at the top → straight to baseline. This is "subtract the known-hot set," **not** "enumerate the traced set" — bounded and sound because the remaining tail is rare by definition.

**Composition with other wrapping modules.** The capture-and-restore design composes with any other module that wraps `.z.*` the same way (the `prom` exporter's `enableInstHdlr`, an auth module's `activate`) provided the toggles nest LIFO — last enabled, first disabled. `disable` cannot tell that something has since wrapped over it; if it runs out of order it restores the pre-otel baseline and drops the outer wrapper. Documented in the reference and pinned by `tests/run-coexist-test.sh`; a guard that detects an over-wrap at `disable` (compare the live handler to the module's own wrapper and refuse or warn) is a candidate hardening item (a planned hardening item).

Make the toggle itself a control verb (traced, since it's rare and interesting), so the demo is: flip on remotely, watch it populate, flip off, watch overhead vanish. The periodic batch flush (§8.4) registers against the application's timer the same way, via `.z.ts: {drain[]}`.

### 7.4 Auto-instrument-at-depth (opt-in debug only)
Walking a namespace at load and `set`-ting each function to a traced version is mechanically possible but **must be opt-in debug mode only** — it reintroduces cardinality explosion × call depth and semantic blindness (every internal helper becomes a span whether meaningful or not).

---

## 8. Span lifecycle API and export pipeline

The verbs below constitute the module's public surface. The module's final statement assembles them into the framework `export` dictionary; internal helpers (the stack, the batch buffer, serialization) stay private (§4.4). Indicative interface:

```q
export:([ start; end; current; traced;        / lifecycle + combinator
          setAttribute; addEvent; addLink; setStatus; recordException;   / span mutators (§8.2)
          inject; extract; snapshot; restore;  / propagation (incl. peach carry, §6.4)
          enable; disable;                      / the hot-swap toggle (§7.3)
          configure; getConfig; getStats;       / config + export self-observability (§8.4)
          flush; drain; shutdown;               / export: sync flush (durable) + async drain (hot path) + exit flush
          version ])                            / module version string (also reported as the OTLP scope.version)
```

Also exported: `startK`/`withSpan` (the kind/attrs/links lifecycle + run-in-span combinator, used by the boundary wrappers and by bespoke instrumentation) and the §9 canary helpers `stackDepth`/`assertEmpty`/`noteLeak`.

### 8.1 Pipeline
`propagators (inject/extract) → handler wrappers (.z.pg/.z.ps) → tracer + span lifecycle → SpanProcessor → exporter → collector → backend`

### 8.2 Span lifecycle verbs
**`end` is the emission trigger — there is no separate "log the span" call.** A span is mutable while live; ending it stamps the end time, freezes it, and hands the now-immutable span to the processor's `onEnd`.

- **`start(name, context, kind, attrs?, links?)`** — generate span id; pull trace id + parent span id from the extracted context, or start a fresh trace; stamp start time (`.z.p`, UTC); record kind. Gate on the sampler / `isRecording` **up front** so an unsampled path does not allocate a span dict only to drop it.
- Mutation verbs (valid only between start and end): **`setAttribute`**, **`addEvent`**, **`addLink(ctx, attrs)`** (the async-update link case — the link carries its **own attribute dict** alongside the linked context, e.g. the relationship or the update sequence number, serialized to the OTLP link's `attributes` array), **`setStatus`** (Ok/Error), **`recordException`** (a `'` signal in a handler → exception event + error status).
- **`end(span)`** — stamp end time (`.z.p`), freeze, dispatch to `onEnd`.
- **`isRecording`** / sampler check — the up-front gate; the one place OTel overhead would otherwise show on a hot path. (Internal helper, not necessarily exported.)

### 8.3 Propagators
- **`inject(context, carrier)`** — write `traceparent` (and `tracestate` if used) into the q message envelope. Format: `00-{32-hex trace id}-{16-hex span id}-{2-hex flags}`.
- **`extract(carrier) → context`** — read it back. On the tick path this is a structural presence check that is always false (no slot present) → near-zero, no branching.
- **`snapshot() → context` / `restore(context)`** — the explicit `peach`/async-seam carry primitives (§6.3, §6.4). `snapshot` captures current top-of-stack as a plain value safe to close over and pass into parallel units or stash in the pending-request table; `restore` re-establishes it as the active context inside that unit.

### 8.4 Export
- **`SpanProcessor.onEnd(span)`** — **batching**: buffer ended spans in a module-private list, export on `batchMax` or on the interval. Never export per-span on the hot path. (Internal.)
- **Export by call-site — the design's core operational fix.** A *synchronous* HTTP POST on q's single thread blocks every query and tick while it waits on a slow/wedged/partitioned collector — observability taking down the thing it observes (the common backend failure, not a clean refusal). So the **constantly-crossed paths** (the interval timer, the `onEnd` size-trigger) export through **`drain` → fire-and-forget async** (`kx.kurl.async`, no callback), which never blocks the serving thread; the **rare explicit durability points** (`flush`, `shutdown`, `disable`) stay **synchronous** (`.Q.hp`) so the OTLP read-back contract and the on-exit flush hold. `kx.kurl` is loaded **guarded** — absent, the async path degrades to the sync POST rather than failing the module load.
- **Exporter — named `flush`/`emit`, never `export`** (the bare name `export` is the reserved framework interface variable, §4.4). Serializes the batch to **OTLP/HTTP JSON** (build the structure as a dict, `.j.j`, POST to the collector's `/v1/traces`, default port **:4318**). HTTP/JSON over gRPC because emitting protobuf-over-gRPC from q is far more painful.
- **Drop-on-fail, but counted.** A failed export drops that batch (bounded memory — the Collector owns durability, §13.2/§13.5); the drop and error are **counted**, never silent. **`getStats`** exposes `exportOk`/`exportErr`/`exportDropped`/`lastExportP`/`asyncExport`/`bufDepth`/`liveSpans`/`leaked`/`liveDropped`/`tpMalformed`/`stackDepth` as the scrape/alarm hook. `tpMalformed` counts rejected/foreign inbound `traceparent`s (§5.2 — a non-zero, climbing value flags an upstream misconfig that would otherwise be a silent re-root). `asyncExport` is `1b` when the non-blocking `kx.kurl` transport loaded and `0b` when the exporter fell back to the synchronous `.Q.hp` path that blocks the serving thread — the module **warns loudly** on that fallback at load (it is a production misconfiguration), and `asyncExport` is the *positive* scrape that confirms the async path is live (async-on would otherwise be invisible, only async-off audible). NB the async path is fire-and-forget (no callback on this build — see CLAUDE.md), so its counters reflect **dispatch, not delivery**; deploy with `endpoint` pointed at a co-located loopback Collector that owns durability.
- **`shutdown`** — synchronous flush of the buffer on process exit so the tail isn't dropped.
- **The interval export is the host's timer, and the module touches `.z.ts` only when asked.** Spans leave on `batchMax` or when the host calls `drain`/`flush`; a quiet process below `batchMax` exports nothing until one of them runs. A host either calls `drain[]` from its own `.z.ts`, or calls **`autoDrain[]`**, the opt-in: it chains onto an existing `.z.ts` (the host's handler runs, then `drain[]`), or installs `.z.ts:{drain[]}` and starts `\t` at `flushMs` when the timer is off (`system"t"` is 0). A running timer keeps its interval. A second call is a no-op. **`stopAutoDrain[]`**, also run by `disable`, undoes exactly what `autoDrain` changed: it restores the host's `.z.ts` (or `\x .z.ts` if there was none) and turns `\t` off only if `autoDrain` turned it on. Like the `.z.pg`/`.z.ps` swap (§7.3) it nests last in first out: a `.z.ts` the host sets after `autoDrain` is dropped by the undo. Both install by plain assignment, not via `.z.M` (§4.4).

### 8.5 ID generation
Trace id = 16 random bytes (32 hex); span id = 8 random bytes (16 hex). Must meet OTel ID requirements (non-zero, sufficient entropy).

---

## 9. Invariants to assert (not trust to discipline)

These fail **silently** and so deserve runtime guards, not comments:

1. **Exception-safe pop** (§6.2) — every span start has a matching end on both normal and error paths. Canary: assert the module-private context stack is empty at boundary-handler entry.
2. **Disable restores the genuine default handler**, never a passthrough (§4.3) — otherwise a permanent interpreted-dispatch tax persists with tracing "off."
3. **Exactly two head samplers** (TP, gateway); every other node parent-only (§5.2) — otherwise a disabled gateway fails to suppress downstream. **Guard:** `parentOnly=1b` on every non-root node makes rooting impossible rather than merely discouraged; `getStats[]`rootSuppressed` climbing on a node is the alarm that something upstream stopped injecting.
4. **TP inbound assumption** — assert/comment that the TP's only traced inbound is the replay/control path, and feed traffic is never traced. True until someone wires a monitoring query directly into the TP; make the assumption explicit so it can't erode silently.

---

## 10. Design principle (the through-line)

Every layer works because **cost lives at a boundary crossed rarely, never on the path crossed constantly**:

- propagation per-handler, not per-verb — paid at the IPC seam, never per call;
- enable/disable by hot-swap, not per-message branch — paid at toggle time, never per tick;
- `upd` carries no `start` call — a decision that doesn't exist, not one that's skipped;
- ambient stack for synchronous depth, explicit carry only across async and `peach` — free where crossed often, explicit only where state was already required.

The limits are not the asterisk on "free" — they are what *buys* the free. The discipline erodes the first time someone adds a flag check "just to be safe," a passthrough handler, or an auto-instrument pass — hence §9.

---

## 11. Decision: parallel execution, and remaining open items

**Traced work may run under `peach`.** The design assumes it can (e.g. a replay parallelizing its log scan), so the propagation model is **three paths**, not two:

1. **Ambient stack** (§6.1) — covers main-thread synchronous depth, automatically and transparently.
2. **Explicit async-seam carry** (§6.3) — context stashed in the pending-request entry across deferred-response hops.
3. **Explicit `peach` snapshot-at-fan-out** (§6.4) — context snapshotted on the main thread before fan-out and closed over per parallel unit.

The third path is **explicit by design, and that is acceptable.** Propagation across `peach` is *not* attempted ambiently — a developer parallelizing traced work must take the explicit step to enlist it (snapshot top-of-stack, pass it into the parallel units). This sits on the correct side of the auto/manual line the rest of the spec already draws (§6 scope statement, §7.1): the ambient stack buys automatic coverage of synchronous depth, and the two seams it provably cannot cross are bridged by deliberate action rather than magic. The implementation must therefore provide a first-class primitive for the snapshot/restore so enlisting `peach` work is a one-liner, not a re-derivation — and must document that **un-enlisted parallel work will silently orphan its spans**, the same failure class as §9 and worth the same explicitness.

### Working assumptions (log and validate during development)
Both sub-questions are resolved provisionally. Build against these, but verify each early in development and revisit the dependent design if it fails.

- **A1 — Replay is async / ack-then-stream (deferred-response shape, §5.1).** Not yet confirmed; assumed async for now. Consequence: the replay span **must live past handler return**, correlated by request id, using the same pending-request machinery as the gateway deferred-response path — *not* a span bracketing the handler body. If replay turns out to block within the handler, simplify to a body-bracketing span. **Validate** by confirming whether the replay verb acks-then-streams or completes synchronously before responding.
- **A2 — The TP is strictly single-threaded on input.** **Validated 2026-09-15 — and found to be build-dependent.** Some KDB-X builds refuse multithreaded input outright (the macOS Community Edition, q 5.0 2026.07.06: `q -p -N` and `\p -N` both signal `-port disabled`); others allow it (the Linux `module-tools` CI image). So A2 is *not* guaranteed by the runtime and the §7.3 caveat is live wherever the mode exists. The guard that makes it safe regardless: `enable[]` **refuses to hot-swap** when `system"p"` is negative, and `tests/test.q` exercises whichever branch the build offers (the refusal, or the guard signalling under a negative port) and restores the port afterwards. Deployments that need tracing on a multithreaded-input process must enable before opening the negative port.

---

## 12. Suggested first deliverable

A minimal but **loadable** `kx.otel` module — `kx/otel/init.q` placed on the search path, consumed as `o:use\`kx.otel` — exercising the framework wiring end to end before any OTLP work:

- module-private context stack with `start` / `end` / `current` (§6.1, §8.2);
- the `.Q.trp`-protected `traced` combinator (§7.1, §6.2);
- `enable` / `disable` performing the handler hot-swap, including correct disable-to-default detection (§7.3, §4.3) and plain-global wrapper installation (`.z.ps: wrapPs`, §4.4);
- `snapshot` / `restore` carry primitives (§6.4) — needed early because A1 (async replay) and `peach` both depend on them;
- stub `inject` / `extract` and a no-op exporter (`flush`) to validate the lifecycle before wiring OTLP;
- the `export` dictionary assembling the above (§8), confirming the public surface loads and the private state is correctly encapsulated.

This proves the module loads, the namespace encapsulation holds, the toggle swaps cleanly, and the context mechanics work — faster than further design discussion will. Defer the batching processor, OTLP/JSON serialization, sampler wiring, and the §4.4 reconciliation with the KDB-X Logging/Telemetry surfaces to a second pass.

---

## 13. Testing and demo environment

The module emits **OTLP/HTTP JSON to `…/v1/traces` on port 4318** (§8.4), so any OTLP-compatible receiver works. Target two tiers — a zero-config inner loop and a richer demo stack — and keep the choice of backend out of the module (it only needs a configurable endpoint via `configure`).

### 13.1 Inner loop / CI — Jaeger all-in-one
A single container is the fastest "did a span land and render correctly" loop, and the right target for validating the §12 skeleton once the no-op exporter is replaced by a real one. Jaeger has embraced OTLP — v1.35+ ingests OTLP directly, and v2 is built *on* the OpenTelemetry Collector — so the module can POST OTLP/HTTP straight to Jaeger with **no Collector in between**.

- Run the all-in-one image: OTLP in on **4317 (gRPC) / 4318 (HTTP)**, UI on **16686**, in-memory storage. Nothing to configure.
- Use it in CI as a smoke test: emit a known trace, query Jaeger's API for it, assert trace/parent/span structure. This is the cheapest regression guard for the lifecycle and propagation logic.
- Jaeger renders **span links**, which is what validates the async-update case (§5.1): a linked span must show as a reference to the producer trace, not a child.

### 13.2 Demo / evaluation — OTel Collector + Grafana Tempo + Grafana

> **Implemented (2026-09):** `OTEL_BACKEND=lgtm bash demo/scripts/up.sh` runs `grafana/otel-lgtm` with `demo/lgtm/otelcol-config.yaml` (tail sampling: keep errors, keep >50 ms, keep ≥4-span traces, 25% of the rest; `file_log` receiver shipping the mesh logs to Loki with `trace_id` as structured metadata), `demo/lgtm/prometheus.yaml` (scrapes the gateway's `/metrics` served by the vendored `prom` module) and the kdb Grafana dashboard. `demo/scripts/verify-lgtm.py` asserts the service set, the cross-process chain, the kept error trace, the Collector's per-policy decisions, the Prometheus scrape including the `otel_*` bridge gauges, and Loki→Tempo correlation.
For anything beyond "it works," put a **Collector** in front of a real backend. The Collector is where the production-shaped concerns live, and several of them are load-bearing for this design:

- **Batching, queueing, retry** — the Collector's `batch` and `sending_queue` absorb backpressure, so the module's own batch buffer (§8.4) can stay simple and lean on the Collector for durability.
- **Tail sampling is a Collector concern, not the module's.** This is the concrete home of the §5.3 gateway tail-sampling story: the module's job is only to **propagate `traceparent` with the flag set so complete traces reach the Collector**; the actual keep-errors/drop-boring decision runs in the Collector's **`tail_sampling` processor** (note: that processor ships in the **contrib** Collector distribution, not core). Head sampling stays in the q module (TP + gateway, §5.2); tail sampling stays in the Collector. State this split explicitly so neither side reimplements the other.
- **Attribute / resource processing** — set `service.name`, environment, and resource attributes at the Collector so the q module doesn't hard-code them.

Behind the Collector, **Grafana Tempo** is the trace backend (native OTLP, object storage via MinIO locally), queried through **Grafana** with TraceQL. Grafana's **`docker-otel-lgtm`** image bundles a Collector + Tempo + Loki + Mimir + Grafana in one container for a one-command demo; a hand-rolled `docker-compose` (Collector → Tempo → MinIO → Grafana, optionally + Loki) gives more control. Demo highlights worth wiring:

- **Service graph + span metrics** (Tempo's `metrics_generator` → Mimir/Prometheus) render the feed → TP → RDB/HDB and client → gateway → backend topology automatically — a strong visual for the "teaser" pitch (§7.2): flip the toggle and the mesh appears.
- **Trace-to-logs correlation** (§4.4): send the logger's JSON lines (from a JSON sink, carrying `trace_id` as an ordinary field) to **Loki**, and configure Grafana's Tempo↔Loki data link on `trace_id`. A span then pivots to its logs and back — the visible payoff of the correlation hook, without needing QLog.

### 13.3 Single-UI alternative — SigNoz
If assembling the Grafana stack is more than wanted, **SigNoz** (OTLP-native, ClickHouse-backed, self-hosted) gives traces, logs, and metrics in one UI with one query surface — lower assembly cost than LGTM, at the price of less modularity. Reasonable as an alternative demo target; not a replacement for the Jaeger inner loop.

*Skip Zipkin and other pre-OTLP backends* — Jaeger supersedes Zipkin for this purpose and speaks OTLP natively.

### 13.4 Demo application under test (the SUT)
The system under test is a **standard KDB-X tick stack** — tickerplant (`tick.q`), RDB (`r.q`), an HDB, and a gateway — with the `otel` module `use`-loaded into each process, and synthetic data supplied by the stock **`kx.datagen.capmkts`** module rather than a hand-rolled generator. Deliberately built from *stock* modules (tick + datagen + otel): the point is that instrumentation is drop-in via the handler hot-swap (§7.3), so the demo doubles as proof that an existing tick deployment can be traced with near-zero code change. Suggested port layout (kept clear of the infra ports in §13.6):

- **Synthetic data via `kx.datagen.capmkts`.** Load with `([getInMemoryTables; buildPersistedDB]): use \`kx.datagen.capmkts`. `getInMemoryTables[]` returns realistic intraday `trade`/`quote`/`master`/`exnames` tables (`(trade;quote;;master;exnames)`) with a real sym universe, exchange codes, and nanosecond trading-day timestamps; the `master`/`exnames` reference tables make the gateway's `lj`/`aj` joins meaningful rather than toy. `buildPersistedDB[path; rows; ([start;end])]` builds the **multi-day partitioned HDB on disk** so historical queries hit real data.
- **Feed — *uninstrumented by design*.** Pulls a day from `getInMemoryTables[]` and replays it into the TP via async `.u.upd[\`trade;…]` / `.u.upd[\`quote;…]` — paced in `.z.ts` batches (simplest) or time-faithful by the `time` column (nicer demo). It carries no trace context, which is the concrete proof of §5.2: feed→TP is untraced and the TP is the trace root, never the feed. Pace it hot enough that the toggle's hot-path effect is visible to the eye.
- **Tickerplant (`:5010`) — instrumented.** Update path = unconditional root, head-only, inject-nothing (§5.2–5.3); replay/control path = traced, deferred-response (A1). Hosts the teaser toggle and is where the hot-path overhead story is shown.
- **RDB (`:5011`) — instrumented, parent-only.** Consumer side of the async `upd` **span link** (§5.1); also serves sync queries via `.z.pg`.
- **HDB (`:5012`) — instrumented, parent-only.** Loads the `buildPersistedDB` output (`\l`) and serves historical slices to the gateway.
- **Gateway (`:5014`) — the second trace root.** Sync client query in `.z.pg`, async deferred fan-out to RDB (+HDB) via the pending-request table keyed by request id, stitch and return (§5.1, A1). `ParentBased` with root fallback (§5.2). Run a `peach` parallel scan for at least one query type to exercise `snapshot`/`restore` (§6.4). Reference joins (`trade lj master`, `aj[\`sym\`time;trade;quote]`) give the traced query bodies real substance.
- **Query-client driver — two modes.** Drives the gateway at a configurable rate. *Uninstrumented* mode → the gateway roots the trace; *instrumented* mode → the client injects a `traceparent` and the gateway continues it, demonstrating the honor-upstream half of §5.2. Query mix should span live-only (RDB), historical-only (HDB), and spanning (RDB+HDB) requests to exercise the full fan-out and join.
- **Replay driver.** Periodically issues replay/control requests to the TP — the operator/tool persona, uninstrumented, so the TP roots the replay trace — exercising the A1 deferred-replay path and the traced control surface.

Each driver maps to a scenario in §13.5: the feed + toggle to #1/#3, the query client to #2/#4, the gateway's `peach` scan to #5, and the logger wiring to #6. The replay driver additionally demonstrates the TP's traced control path distinct from its untraced update path. Note `kx.datagen.capmkts` is a dotted submodule and, like all modules, must be loaded before any `peach` section (§4.4).

### 13.5 Demo scenarios → what each validates
The demo should deliberately exercise the cases the design spent effort on, not just a happy-path span:

1. **Toggle on/off** (§7.3) — boundary teaser spans appear across the control surface and vanish cleanly; watch overhead return to baseline. The headline demo.
2. **Sync query** (§5.1) — clean parent→child across client → gateway → backend; the service graph populates.
3. **Async update** (§5.1) — TP→RDB `upd` renders as a **span link**, not a child; confirms producer/consumer semantics.
4. **Deferred-response gateway** (§5.1, A1) — parent→child reconstructed across two async hops via request id; confirms the pending-request carry.
5. **`peach` fan-out** (§6.4) — parallel units parent correctly via `snapshot`/`restore`; deliberately run an *un-enlisted* parallel unit to show the orphaned-span failure mode (§9) so the guard's value is visible.
6. **Trace-log correlation** (§13.2) — click a span, jump to its log lines in Grafana via `trace_id`.

### 13.6 Endpoints reference
- Module exporter target: `http://<collector-or-jaeger>:4318/v1/traces` (OTLP/HTTP JSON).
- Jaeger all-in-one UI: `:16686`. Collector OTLP receivers: `:4317` gRPC, `:4318` HTTP. Grafana: `:3000`. Tempo (in-cluster) query: `:3200`.
- SUT processes (§13.4): TP `:5010`, RDB `:5011`, HDB `:5012`, gateway `:5013` (the reference-tick default); feed and drivers connect outward and need no listening port.
- **`configure` keys (validated).** `endpoint` (empty = no-op exporter, else `http(s)://…`), `serviceName`, `batchMax` (≥1), `flushMs` (>0; the `\t` interval in ms that `autoDrain` starts when the timer is off, read when `autoDrain` is called; ignored otherwise, §8.4), `sampleRatio` (within `0 1f`), `maxLive` (≥1; admission cap bounding the live-span map), `trustInbound` (boolean; §5.2 — force-sample an inbound-parented boundary span), `parentOnly` (boolean; §5.2/§9.3 — never root a recording trace), `debug` (boolean). `resource` (symbol-keyed dict of atoms/strings, default empty; exported as OTLP resource attributes beside `service.name`, which stays owned by `serviceName` and is refused here). At load the module reads the standard environment variables before any `configure` call, which overrides them: `OTEL_SERVICE_NAME` → `serviceName`; `OTEL_RESOURCE_ATTRIBUTES` (`k=v,k=v`, first `=` splits, no percent-decoding; a `service.name` entry sets `serviceName` only when `OTEL_SERVICE_NAME` is unset) → `resource`; `OTEL_EXPORTER_OTLP_TRACES_ENDPOINT` verbatim, else `OTEL_EXPORTER_OTLP_ENDPOINT` + `/v1/traces` → `endpoint`. An invalid env endpoint is warned about and ignored, never fatal at `use`. `configure` **rejects** unknown keys and out-of-range values rather than silently degrading — e.g. `batchMax 0` would otherwise turn the batcher into a per-span synchronous POST on the message path.
- Keep these in `configure` / env, never hard-coded, so the same module binary runs against the inner loop and the demo stack unchanged.
