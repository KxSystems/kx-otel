# AGENTS.md: kx.otel

## What this is

`kx.otel` is a KDB-X module: OpenTelemetry-compatible distributed tracing for a q/kdb+ process mesh (feedhandler,
tickerplant, RDB/HDB, gateway and client). An instrumented process loads it with `o:use\`kx.otel` and calls the public
verbs (`o.start`, `o.traced`, `o.enable`, ...). Spans export as OTLP/HTTP JSON to any OTel backend. The design spec is
[docs/otel-q-tracing-spec.md](docs/otel-q-tracing-spec.md), and it is canonical: read it before changing behaviour.

Cost lives at boundaries crossed rarely, never on the path crossed constantly. With tracing off, the tick-ingest path
pays nothing per message, because the handler is swapped rather than branched on.

## Contracts

A change to any of these is an API change. Update the spec and add a test in the same change, name the contract in the
commit message, and add a **Breaking** or **Changed** bullet under `[Unreleased]` in `CHANGELOG.md`.

- **The `export` verb surface.** `start`, `end`, `current`, `traced`, the mutation verbs, `inject`, `extract`,
  `snapshot`, `restore`, `enable`, `disable`, `configure`, `getConfig`, `getStats`, and the exporter verbs `flush`,
  `drain`, `shutdown`. The exporter is `flush` or `emit`, never `export`, which is a reserved framework name.
  Mutable config is reached only through verbs, never as exported variables. `getStats` is the health scrape hook.
- **The sampling model.** Span semantics follow message semantics, not process role. There are three inbound classes:
  qIPC sync (`.z.pg`), qIPC async or update (`.z.ps`), and HTTP (`.z.ph`, with the traceparent taken from the header).
  Exactly two head samplers exist, the tickerplant and the gateway. Every other node is parent-only.
- **The wire format.** W3C `traceparent` (`00-{32 hex}-{16 hex}-{2 hex}`) rides in the message envelope, since qIPC has
  no header slot. Export is OTLP/HTTP JSON to `/v1/traces`. The endpoint and every port come from `configure` or the
  environment, never hard-coded.

## Traps

These fail silently, so the module carries runtime guards for them rather than comments.

- **Pop the span stack on every path.** Each span start needs a matching end on both the normal and the signal path,
  through `.Q.trp` or `@[;;]`. A leaked frame mis-parents every later span until restart.
- **Disable restores the genuine default handler**, for example `\x .z.ps`, never a passthrough such as `{value x}`.
  Defining any `.z` handler opts that message class out of kdb's native C dispatch, and a passthrough adds an
  interpreted tax that no profiler shows.
- **Handler toggles nest last-in, first-out.** `enable` captures the live `.z.*` handlers and `disable` restores exactly
  those. A module that wraps the same handlers must be enabled before otel, or otel's `disable` drops it.
- **Private state lives in the module namespace.** At top level use `:`, because the module namespace is already
  current. Inside a function reach module globals with `::`. A top-level `::` throws `'assign`.
- **Installing handlers needs no `.z.M` or `.z.m`.** An exported lambda keeps its module namespace when assigned to a
  global, so `.z.ps: wrapPs` reaches private state directly.
- **Bind kx.kurl, do not just load it.** Assign `.kurl:use\`kx.kurl`, or `.kurl.async` is undefined. Without kurl the
  exporter falls back to synchronous `.Q.hp`, which blocks the serving thread, and it warns loudly on purpose.
- **kx.kurl's `(callback; fn)` pair form is rejected on this build.** Use no callback, or a bare function. A fire-and-forget
  export therefore reports dispatch, not delivery, in `getStats`.
- **Peach threads refuse sockets and `system`.** Do the IPC on the main thread before the fan-out. Pass the lambda
  itself to `peach`, not `{...}[]`, which calls it once on the main thread.
- **Load the module before any `peach` section.** A peach unit may call cached verbs but cannot load a module.
- **Multithreaded input (`\p -N`) depends on the build.** Some builds refuse it. Branch on a probe, never assert either
  way, and restore `system"p"` afterwards.
- **`string` on a char vector explodes it.** Guard with `$[10h=type x; x; string x]`.
- **`"j"$` casts ASCII codes; `"J"$` parses numbers.** Use `"J"$` for numbers from strings or command-line arguments.
- **A qIPC address needs a host.** `` `:host:port `` is a socket. `` `:5010 `` is a file, and it succeeds silently.
- **Right-to-left evaluation.** `count x and EXPR` parses as `count (x and EXPR)`. `&` and `|` are min and max, not
  logical operators, and they do not short-circuit.
- **Reserved words.** Verb names such as `get`, `log`, `parse` and `over` throw when used as bare names or parameters.
  Re-check them when the surface grows.
- **Q seeds its RNG identically at every start.** Seed per process (`\S`), or two processes mint the same trace ids.
- **PyKX turns a Python `str` into a q symbol.** Send char-vector fields as `bytes`.
- **The module's private namespace has a digit in it.** `kx.otel` lives at `` .m.kx.0otel ``, so look it up by name.

## Before committing

1. Run `q tests/test.q` and `bash tests/run-otlp-test.sh`, and confirm both are green. For propagation or lifecycle
   changes, also run the join and HTTP tests, and `q bench/bench.q` for hot-path changes.
2. Add or update a test for new behaviour, and a runtime guard for any invariant the change touches.
3. Update the spec in `docs/otel-q-tracing-spec.md` when a contract changes: verb surface, sampling, wire format, or
   config keys.
4. A user-visible change gets a bullet under `[Unreleased]` in `CHANGELOG.md`, in the same commit. Internal refactors and
   test-only changes do not.
5. Commit with real newlines in the body, and keep one concern per commit.
