# Glossary

Terms for tracing, metrics and logging across a kdb+tick system. Design detail lives in
[otel-q-tracing-spec.md](docs/otel-q-tracing-spec.md) and the design notes in kx-tick-observability (`docs/design/`).

## Telemetry pipeline

**OTel Collector**
: The OpenTelemetry Collector process that receives traces, metrics and logs from the q processes,
samples them, and ships them to a backend. The only place a backend vendor is named. Always written
"OTel Collector", never bare "collector".
_Avoid_: collector, agent

**Metric collector**
: A function run at scrape time that reads a process's current state (table sizes, subscriber
counts) and reports it as metric values.
_Avoid_: collector (alone), sampler

**Backend**
: Where telemetry is stored and viewed: the Grafana stack (Tempo, Loki, Prometheus), Datadog,
Elastic, New Relic.
_Avoid_: vendor (for the system itself), sink

**Head sampler**
: A process that decides, when a trace starts, whether it is recorded. A tick system has exactly two:
the tickerplant (control path only) and the gateway. Every other process follows its parent's decision.

**Tail sampling**
: Deciding which whole traces to keep after they finish (errors, slow, multi-hop), done in the OTel
Collector.

## Identity

**Stack**
: One deployed tick system: the set of processes started together.

**Role**
: The job a process does in a stack: TP, RDB, HDB, GW, FH, RTE. Scaled copies share one role.

**Instance**
: One running process of a role, such as `RDB_1`.
_Avoid_: proc (except as the metric label name), node

**Service**
: What a backend groups telemetry by: one per role, named in lower case (`rdb`). All instances of a
role are one service.

## Signals

**Attribute**
: A key/value pair attached to a span or a log record.
_Avoid_: field, tag (except for Datadog's own tags), label (reserved for metrics)

**Label**
: A key/value pair that identifies a metric series. Labels must have a bounded set of values.

**Context provider**
: Something that adds attributes to every log record a process writes, such as the current trace and
span ids.

## Tick operations

**EOD (end of day)**
: The daily rollover in which subscribers write the day's data to the HDB and clear it from memory.

**RDB lag**
: How far behind real time an RDB's data is: now minus the newest timestamp in a table.
_Avoid_: latency (that is for queries), backlog

## Layers

**Tick overlay (`tickobs`)**
: (Lives in kx-tick-observability.) Instrumentation that attaches to any system speaking the kdb+tick protocol (classic kdb+tick, the
RA's `tick`, `tick-x` and `core`) without editing it.
_Avoid_: wrapper (that is how it attaches, not what it is)

**kdb+tick protocol**
: The names a tick system shares: `.u.pub`, `.u.sub`, `.u.w`, `.u.i`, `.u.j`, `.u.L`, `upd`, `.u.end`,
`.u.rep`.
