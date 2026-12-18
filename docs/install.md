# Installation

## Prerequisites

- **KDB-X** with the module framework (`use`). Verified on q `2026.05.01` (`.z.K` `5f`). A
  valid kdb license must be resolvable (KDB-X resolves it relative to the `q` binary, e.g.
  `~/.kx/kc.lic`).
- An **OTLP/HTTP receiver** to send spans to — Jaeger, an OpenTelemetry Collector, Grafana
  Tempo, or SigNoz. The module POSTs OTLP/HTTP JSON to `…/v1/traces` (default port `4318`).
  Not required to *load* the module — with no endpoint configured it is a no-op exporter.
- For the demo and the OTLP backend: **Docker** (or a compatible runtime such as `colima`).

No third-party q dependencies — `otel` uses only built-ins (`.Q.hp` for the HTTP POST,
`.j.j` for JSON). It does **not** depend on PyKX.

## Install the module

`otel` resolves via the framework's module search path (`$QHOME/mod`, any entry on `QPATH`,
or a path registered in `.Q.m.SP`). Two options:

### Development (symlink the checkout)

```bash
bash scripts/dev-install.sh          # symlinks ./kx/otel onto $QHOME/mod/kx, edits picked up live
```

This links `kx/otel/` into `${QHOME:-~/.kx}/mod/kx/otel`, so `use\`kx.otel` loads your working tree.

### Manual

Copy or symlink the `kx/otel/` directory (containing `init.q`) onto the search path, as `kx/otel`:

```bash
mkdir -p "$QHOME/mod/kx" && ln -s "$PWD/kx/otel" "$QHOME/mod/kx/otel"        # or any directory on QPATH / .Q.m.SP
```

### Verify

```bash
q -q <<< 'o:use`kx.otel; -1 "loaded ",string[count key o]," verbs: ",", " sv string key o; exit 0'
```

You should see the 22 public verbs (`start`, `end`, `traced`, `enable`, `configure`, …).

## Stand up an OTLP backend

The fastest inner loop is **Jaeger all-in-one** — it ingests OTLP directly (no Collector
needed) and renders span links:

```bash
docker compose -f demo/docker-compose.yml up -d jaeger      # OTLP :4318, UI :16686
```

Point the module at it:

```q
o: use `kx.otel;
o.configure[(enlist`endpoint)!enlist "http://localhost:4318/v1/traces"];
```

For a richer demo (service graph, trace↔logs), the optional Grafana stack:

```bash
docker compose -f demo/docker-compose.yml --profile lgtm up -d     # Grafana UI :3000
```

## Verify end to end (no Docker required)

The OTLP export path is testable against a bundled stdlib receiver:

```bash
bash tests/run-otlp-test.sh          # starts the mock receiver, exports a trace, asserts structure
```

And the deterministic unit suite:

```bash
q tests/test.q                       # lifecycle, propagation, hot-swap — 41 cases
```

## Next

- [reference.md](reference.md) — the verb surface, configuration keys, and the wire contract.
- [../demo/README.md](../demo/README.md) — the instrumented demo mesh and its scenarios.
