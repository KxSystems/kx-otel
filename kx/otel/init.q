// otel — OpenTelemetry-compatible distributed tracing for a q/kdb+ mesh.
//
// A KDB-X module. Load into an instrumented process with:
//     o:use`kx.otel
// then call o.start / o.traced / o.enable / o.configure / ... (see `export` at foot).
//
// Design spec: docs/otel-q-tracing-spec.md. Everything in this file lives in the module's
// private namespace; only the `export` dict at the foot is visible to the application.
// Module-global state is assigned with single-colon at top level (the module namespace
// is already current) and reached with `::` from inside functions (§4.4).
//
// NB: the module does not use `.z.M` / `.z.m` (spec §4.4). It doesn't need them: an exported
// module lambda retains its module namespace when assigned to a global, so `.z.ps: wrapPs`
// reaches private state directly. (They were absent on the q 2026.05.01 build this was first
// written against and exist on current KDB-X; the design holds either way.)

// ============================ version ============================
// Single source of the module version: reported as the OTLP scope.version and by the
// exported `version` verb. The release process bumps this and the CHANGELOG heading together.
VERSION:"0.2.0";
version:{[] VERSION}

// ============================ configuration ============================
// Mutable; reached only through the configure / getConfig verbs (never as an export var).
cfg:(`endpoint`serviceName`batchMax`flushMs`sampleRatio`maxLive`trustInbound`parentOnly`debug`resource)!
    ("http://localhost:4318/v1/traces"; "q-otel"; 512; 5000; 1f; 100000; 0b; 0b; 0b; ()!());

validEp:{[ep] (0=count ep) or any ep like/: ("http://*"; "https://*")}
SVCNAME:`$"service.name";
// resource: symbol-keyed dict of atoms or strings, exported as OTLP resource attributes beside
// service.name. service.name itself is owned by serviceName, so it is refused here.
RESTYPES:-1 -5 -6 -7 -8 -9 -11 10h;
validRes:{[r] $[99h<>type r; 0b; 0=count r; 1b; 11h<>type key r; 0b;
  SVCNAME in key r; 0b; all (type each value r) in RESTYPES]}

// ---- standard OTEL_* environment variables, read once at load; configure overrides them ----
// OTEL_RESOURCE_ATTRIBUTES is "k=v,k=v" (the first = splits; no percent-decoding). An entry with
// no = or an empty key is skipped. A bad endpoint is warned about and ignored, never fatal at load.
parseResAttrs:{[s]
  kv:{[e] i:e?"="; $[i<count e; (trim i#e; trim (i+1)_e); ()]} each "," vs s;
  kv:kv where {[x] $[2=count x; 0<count first x; 0b]} each kv;
  $[count kv; (`$kv[;0])!kv[;1]; ()!()] }
envCfg:{[]
  c:(enlist`)!enlist(::);                       / a general value list: a dictionary assigned first into ()!() makes it a table
  r:$[count a:getenv`OTEL_RESOURCE_ATTRIBUTES; parseResAttrs a; ()!()];
  if[SVCNAME in key r; c[`serviceName]:r SVCNAME; r:SVCNAME _ r];
  if[count n:getenv`OTEL_SERVICE_NAME; c[`serviceName]:n];
  if[count r; c[`resource]:r];
  ep:$[count e:getenv`OTEL_EXPORTER_OTLP_TRACES_ENDPOINT; e;
       count e:getenv`OTEL_EXPORTER_OTLP_ENDPOINT; ({$["/"=last x; -1_x; x]} e),"/v1/traces"; ""];
  if[count ep; $[validEp ep; c[`endpoint]:ep; -2 "[otel] WARNING: ignoring OTEL_EXPORTER_OTLP_*ENDPOINT ",ep," (want http(s)://...)"]];
  ` _ c }
cfg:cfg,envCfg[];
// Validate before merge: a silently-degrading value (batchMax 0 -> per-span sync POST; sampleRatio
// out of range) is the 3am-incident class. Each test sits in its own $[key in key c;..;0b]
// short-circuit — a non-short-circuit `and` over a missing key would 'type (§13.6).
configure:{[c]
  bad:key[c] except key cfg;
  if[0<count bad; '"otel.configure: unknown key(s) ",", " sv string bad];
  if[$[`batchMax    in key c; c[`batchMax]<1;                  0b]; '"otel.configure: batchMax must be >= 1"];
  if[$[`maxLive     in key c; c[`maxLive]<1;                   0b]; '"otel.configure: maxLive must be >= 1"];
  if[$[`flushMs     in key c; c[`flushMs]<=0;                  0b]; '"otel.configure: flushMs must be > 0"];
  if[$[`sampleRatio in key c; not c[`sampleRatio] within 0 1f; 0b]; '"otel.configure: sampleRatio must be within 0 1f"];
  if[$[`endpoint    in key c; not validEp c`endpoint;          0b]; '"otel.configure: endpoint must be empty or http(s)://"];
  if[$[`trustInbound in key c; -1h<>type c`trustInbound;       0b]; '"otel.configure: trustInbound must be a boolean"];
  if[$[`parentOnly  in key c; -1h<>type c`parentOnly;         0b]; '"otel.configure: parentOnly must be a boolean"];
  if[$[`resource    in key c; not validRes c`resource;         0b]; '"otel.configure: resource must be a symbol-keyed dict of atoms/strings, without service.name"];
  cfg::cfg,c; cfg }      // merge validated overrides into cfg, return effective config
getConfig:{[] cfg}

dbg:{[m] if[cfg`debug; -1 "[otel] ",m;]}   // internal log, silent unless cfg`debug

// ============================ ids & time ============================
EPOCH_NS:946684800000000000j;        // ns between 1970-01-01 (unix) and 2000-01-01 (kdb)
unixNs:{[p] EPOCH_NS+`long$p}        // q timestamp -> unix nanos (long)
// Hex ids by indexing a nibble table — far cheaper than `raze string \`byte$N?256`
// (no byte cast / per-byte string / raze), which matters on the span hot path (§8.2).
HEXCH:"0123456789abcdef";
newTrace:{[] HEXCH 32?16}    // 32 lowercase hex chars = 16 bytes
newSpan:{[]  HEXCH 16?16}    // 16 lowercase hex chars = 8 bytes
// q seeds its RNG identically on every process start, so without this two processes in
// the mesh would mint the SAME trace ids. Seed per-process from pid + wall-clock nanos.
// (Adequate entropy for trace ids; a deployment wanting cryptographic strength should
// re-seed from a stronger source.)
seedRng:{[] system "S ",string `int$((`long$.z.p) + 1048576 * `long$.z.i) mod 2147483647;}
seedRng[];

// ============================ context model ============================
// A "context" is the propagation-safe handle to a span: just enough to parent a child
// or write a W3C traceparent. It is what start/current/snapshot return and inject writes.
emptyCtx:`traceId`spanId`sampled`tracestate!("";"";0b;"");
isEmpty:{[c] $[99h<>type c; 1b; 0=count c`traceId]}

// ============================ live spans + ambient stack ============================
// stk : ordered list of context dicts — the ambient current-context stack (§6.1).
//       Pushed on span start, popped on span end. last stk = the active context.
// live: spanId(sym) -> full span dict. Only *recording* (sampled) spans land here;
//       unsampled spans still push a context (for consistent parenting) but allocate
//       no span dict (§8.2 up-front gate).
stk:();
live:()!();
leaked:0j; liveDropped:0j; tpMalformed:0j; rootSuppressed:0j;   // §9.1 canary count + admission-cap drops + rejected traceparents + roots refused under parentOnly (all surfaced via getStats)
// Boundary entry must find an EMPTY stack (§9); a frame present is a leaked span from a prior
// handler that would mis-parent every later span. Detect, count, reset — warn, never silent.
noteLeak:{[] d:count stk; if[0<d; leaked::leaked+d; stk::(); -2 "[otel] WARNING: ",string[d]," leaked frame(s) at boundary entry; reset"]; }

KIND_INT:`unspecified`internal`server`client`producer`consumer!0 1 2 3 4 5;
STATUS_INT:`unset`ok`error!0 1 2;

// ---- sampler (head sampling; called only at trace roots, §5.2) ----
shouldSample:{[] cfg[`sampleRatio] > first 1?1f}
// §5.2 / §9.3 parent-only invariant, enforced in configuration: a node with parentOnly=1b records iff it
// RECEIVED sampled=1 - as a parent, or as a span LINK passed at start (the async-update consumer, §5.1, is
// a new root linked to the producer; the producer's flag is what it received). It never runs its own head
// sampler. A refused root still mints a (non-recording) context so nesting/current[] stay consistent and
// a traceparent with flags 00 propagates downstream, but nothing is buffered or exported; the refusal is
// counted for the scrape. Only the two designated head samplers (TP, gateway) run with parentOnly=0b.
rootSample:{[lnks] $[cfg`parentOnly; $[any {[l] $[99h=type l; l`sampled; 0b]} each lnks; 1b; [rootSuppressed::rootSuppressed+1; 0b]]; shouldSample[]]}

// A span link is a linked context + its own attribute dict (§8.3). One uniform shape feeds both
// the startK `links` param and addLink, so spanJson serializes every link identically.
mkLink:{[ctx;attrs] `ctx`attrs!(ctx; attrs)}

// ---- lifecycle ----
// startK[name; parent; kind; attrs; links] -> context handle.
// parent is a context dict (child) or emptyCtx/(::)/() (root → head sampler decides).
startK:{[nm;parent;knd;attrs;lnks]
  isRoot:isEmpty parent;
  smpl:$[isRoot; rootSample lnks; parent`sampled];
  tid:$[isRoot; newTrace[]; parent`traceId];
  pid:$[isRoot; ""; parent`spanId];
  sid:newSpan[];
  ts:$[isRoot; ""; parent`tracestate];
  c:`traceId`spanId`sampled`tracestate!(tid; sid; smpl; ts);
  if[smpl;
    $[(count live)<cfg`maxLive;
      live[`$sid]:`traceId`spanId`parentId`name`kind`startP`endP`attrs`events`links`status`statusMsg!
        (tid; sid; pid; $[10h=type nm; nm; string nm]; knd; .z.p; 0Np; attrs; (); mkLink[;()!()] each lnks; `unset; "");
      liveDropped::liveDropped+1] ];   // refuse new live entries past the cap (bounds memory); count the drop
  stk,:enlist c;                     // push (always — keeps current[] / nesting consistent)
  c }

start:{[nm;parent] startK[nm; parent; `internal; ()!(); ()]}
current:{[] $[count stk; last stk; emptyCtx]}

// end[ctx] -> ctx. Pops the stack, finalizes & emits the span if it was recording.
end:{[c]
  if[count stk; stk::-1_stk];        // pop top (push/pop are balanced via .Q.trp, §6.2)
  sid:`$c`spanId;
  if[sid in key live;
    sp:live sid;
    sp[`endP]:.z.p;
    live::sid _ live;
    onEnd sp ];
  c }

// ---- span mutation verbs (valid between start and end; no-op on unsampled spans) ----
// Amend-at-depth (no whole-span read-modify-write copy). setAttribute uses a join-upsert so the
// attrs value side stays a general list — setting two differently-typed attrs no longer signals 'type.
setAttribute:{[c;k;v] sid:`$c`spanId; if[sid in key live; live[sid;`attrs]:live[sid;`attrs],(enlist k)!enlist v]; c}
addEvent:{[c;nm;attrs] sid:`$c`spanId; if[sid in key live; live[sid;`events],:enlist(.z.p; $[10h=type nm;nm;string nm]; attrs)]; c}
addLink:{[c;linkedCtx;attrs] sid:`$c`spanId; if[sid in key live; live[sid;`links],:enlist mkLink[linkedCtx;attrs]]; c}
setStatus:{[c;st;msg] sid:`$c`spanId; if[sid in key live; live[sid;`status]:st; live[sid;`statusMsg]:$[10h=type msg;msg;string msg]]; c}
recordException:{[c;e;bt] addEvent[c; "exception"; `exception.message`exception.stacktrace!($[10h=type e;e;string e]; @[{.Q.sbt x};bt;{""}])]}

// ============================ traced combinator (§7.1) ============================
// Run f[arg] inside a span named nm; parent = ambient current[]. Exception-safe:
// the span is ended exactly once on both the normal and the signal path (§6.2),
// and the original error is re-signalled so callers see no behavioural change.
withSpan:{[c;f;a]
  res:.Q.trp[{[f;a] (1b; f a)}[f;]; a; {[c;e;bt] setStatus[c;`error;e]; recordException[c;e;bt]; (0b;e)}[c]];
  end c;
  $[first res; last res; 'last res] }

traced:{[nm;f] {[nm;f;a] withSpan[startK[nm; current[]; `internal; ()!(); ()]; f; a]}[nm;f]}

// ============================ propagation (§8.3) ============================
// W3C traceparent: 00-{32hex trace}-{16hex span}-{2hex flags}. Carried in the q message
// envelope (qIPC has no header slot, §4.1) as a tagged 3-list (`otelmsg; traceparent; msg).
fmtTp:{[c] "00-",c[`traceId],"-",c[`spanId],"-",$[c`sampled;"01";"00"]}
// Validate before trusting: a malformed/truncated/foreign traceparent must root a fresh trace,
// never silently mint an out-of-bounds-null trace id that then propagates across the mesh (§5.2).
// NB p 1 2 3 is index-at (not 1 2 3#p reshape); the non-short-circuit `and` is safe because OOB
// indices yield "" so the length checks fall to 0b without signalling.
parseTp:{[s]
  p:"-" vs s;
  $[(4<=count p) and (2=count p 0) and (32=count p 1) and (16=count p 2) and (2=count p 3) and all (raze p 1 2 3) in HEXCH;
    `traceId`spanId`sampled`tracestate!(p 1; p 2; "01"~p 3; "");
    [tpMalformed::tpMalformed+1; emptyCtx]] }   // count the reject — a silent drop hides upstream misconfig (§5.2/§8.4)
inject:{[c;msg] $[isEmpty c; msg; (`otelmsg; fmtTp c; msg)]}      // wrap msg with context
extract:{[carrier]                                                // -> (ctx; innerMsg)
  $[(0h=type carrier) and (3=count carrier) and `otelmsg~first carrier;
    (parseTp carrier 1; carrier 2);
    (emptyCtx; carrier)] }

// snapshot/restore — explicit carry primitives for async seams (§6.3) and peach (§6.4).
// snapshot captures the active context as a plain value safe to close over / stash;
// restore re-establishes it as active on THIS thread's stack (main-thread / async-reply
// use). Under peach a unit cannot mutate the shared stack — pass the snapshot as the
// explicit `parent` to startK instead (§6.4); un-enlisted peach work orphans its spans.
snapshot:{[] current[]}
restore:{[c] stk,:enlist c; c}

// ============================ batch processor & OTLP/JSON export (§8.4) ============================
buf:();      // ended span dicts awaiting flush
// kx.kurl provides a NON-blocking async POST. Guard the load so a process without the module
// degrades to the synchronous path instead of failing to load (§8.4).
KURL_OK:@[{.kurl:use`kx.kurl; 1b}; ::; {0b}];   // BIND the namespace (not just load) so .kurl.async resolves
// Warn LOUDLY when async is unavailable — do NOT swallow it. The sync fallback POSTs via .Q.hp on the
// timer/onEnd path, blocking the serving thread (the exact stall §8.4 exists to avoid), so a process
// running this way is a production MISCONFIGURATION the operator must see. (kx.kurl ships with kdb-x;
// its absence means a broken/partial install. q's own loader also prints a "tried the following paths"
// list above on the miss — that's the signal, not noise; CI asserts kurl is present, see the test suite.)
if[not KURL_OK; -2 "[otel] WARNING: kx.kurl unavailable -> async export DISABLED; exporter falls back to SYNCHRONOUS .Q.hp, which BLOCKS the serving thread (§8.4). Not for production: install kx.kurl."];

// onEnd can fire on the serving thread when a span ends mid-query, so the size-triggered export
// must be ASYNC (drain) — never the blocking synchronous flush (§8.4 / FLAGSHIP #1).
onEnd:{[sp] buf,:enlist sp; if[cfg[`batchMax]<=count buf; drain[]];}

// OTLP/HTTP JSON. trace/span ids are lowercase hex; timestamps are unix-nanos strings
// (avoids JSON float-precision loss on >2^53 nanos); int attrs are strings per the spec.
attrVal:{[v]
  t:type v;
  $[10h=t;        (enlist`stringValue)!enlist v;
    -11h=t;       (enlist`stringValue)!enlist string v;
    t in -7 -6 -5h;(enlist`intValue)!enlist string v;
    t in -9 -8h;  (enlist`doubleValue)!enlist v;
    -1h=t;        (enlist`boolValue)!enlist v;
    (enlist`stringValue)!enlist .Q.s1 v] }
attrsArr:{[d] $[count d; {[k;v] `key`value!(string k; attrVal v)}'[key d; value d]; ()]}

spanJson:{[sp]
  d:`traceId`spanId`name`kind`startTimeUnixNano`endTimeUnixNano`attributes`status!
    (sp`traceId; sp`spanId; sp`name; KIND_INT sp`kind;
     string unixNs sp`startP; string unixNs sp`endP;
     attrsArr sp`attrs; `code`message!(STATUS_INT sp`status; sp`statusMsg));
  if[count sp`parentId; d[`parentSpanId]:sp`parentId];
  if[count sp`events; d[`events]:{[e] `timeUnixNano`name`attributes!(string unixNs e 0; e 1; attrsArr e 2)} each sp`events];
  if[count sp`links;  d[`links]:{[l] `traceId`spanId`attributes!((l`ctx)`traceId; (l`ctx)`spanId; attrsArr l`attrs)} each sp`links];
  d }

otlpBody:{[spans]
  resource:(enlist`attributes)!enlist attrsArr ((enlist SVCNAME)!enlist cfg`serviceName),cfg`resource;
  scope:`name`version!("otel-q";VERSION);
  scopeSpans:enlist `scope`spans!(scope; spanJson each spans);
  (enlist`resourceSpans)!enlist enlist `resource`scopeSpans!(resource; scopeSpans) }

// endpoint "" = no-op exporter (§12). NB `and` is min and does NOT short-circuit, so both
// operands must be booleans (not a bare `count`, which would make this a fragile min).
postHdr:(enlist "Content-Type")!enlist "application/json";
post:{[body] .Q.hp[cfg`endpoint; "application/json"; body]}                                     // SYNCHRONOUS (blocks the thread)
postAsync:{[body] $[KURL_OK; .kurl.async (cfg`endpoint; `POST; `body`headers!(body; postHdr)); post body]}  // non-blocking; degrades to sync if kx.kurl absent
emit:{[spans;sync] if[(0<count spans) and 0<count cfg`endpoint; $[sync; post; postAsync] .j.j otlpBody spans]; }

// Export by call-site (§8.4 / FLAGSHIP #1): the constantly-crossed paths (timer, onEnd) DRAIN
// asynchronously and never block the serving thread; the rare explicit durability points (public
// flush, shutdown, disable) stay SYNCHRONOUS so the OTLP read-back contract and on-exit flush hold.
// Export self-observability: drop-on-fail is the bounded policy (§8.4/§13.5), but COUNT the drop —
// silent loss leaves an operator reading a dashboard with gaps and no signal. Take the batch count
// in flushWith scope, NOT inside the @[] error lambda (q lambdas have no lexical closure — the
// handler cannot see sp/n, and a naive reference would itself signal). NB async (drain) cannot see
// a delivery failure (fire-and-forget, no callback) — exportOk there counts DISPATCH, not delivery.
exportOk:0j; exportErr:0j; exportDropped:0j; lastExportP:0Np;
flushWith:{[sync]
  if[count buf;
    sp:buf; n:count sp; buf::();
    ok:@[{[s;y] emit[s;y]; 1b}[;sync]; sp; {[e] -2 "[otel] export failed: ",e; 0b}];
    $[ok; [exportOk::exportOk+n; lastExportP::.z.p]; [exportDropped::exportDropped+n; exportErr::exportErr+1]] ]; }
flush:{[] flushWith 1b}       // public / durable: synchronous
drain:{[] flushWith 0b}       // hot path / timer: fire-and-forget async
shutdown:{[] flushWith 1b}
// asyncExport surfaces WHICH export transport is live: 1b = non-blocking kx.kurl (the intended path),
// 0b = the synchronous .Q.hp fallback that blocks the serving thread (§8.4). The module shouts on the
// fallback at load, but a running process needs a POSITIVE scrape too — otherwise async-on is invisible
// and only async-off is audible. NB it reflects the available transport, not per-POST delivery (the async
// path is fire-and-forget, no callback on this build).
getStats:{[] `exportOk`exportErr`exportDropped`lastExportP`asyncExport`bufDepth`liveSpans`liveDropped`leaked`tpMalformed`rootSuppressed`stackDepth!
  (exportOk; exportErr; exportDropped; lastExportP; KURL_OK; count buf; count live; liveDropped; leaked; tpMalformed; rootSuppressed; count stk)}

// ============================ enable / disable hot-swap (§7.3) ============================
// "Off by default, near-zero when off": the toggle swaps the application's .z.ps/.z.pg
// at toggle time rather than branching per message. Disable restores the *genuine
// default* handler (\x), never a passthrough (§4.3/§9.2) — a passthrough would impose a
// permanent interpreted-dispatch tax. basePs/basePg hold the saved baseline; (::) marks
// "was the default".
basePs:(::);
basePg:(::);
basePh:(::);   // saved .z.ph (HTTP); (::) = no custom HTTP handler present, so we don't wrap it
enabled:0b;
hotPs:(::);    // resolved .z.ps hot-path dispatch target, set once in enable[] (avoids the per-tick runBase branch)

runBase:{[b;m] $[(::)~b; value m; b m]}    // (::) baseline = genuine default = `value`
// op name / verb symbol from a message. NB right-to-left: `count x and EXPR` parses as
// `count(x and EXPR)` — so guard count first in its own nested $[ ] and never chain a
// bare `count x` into an `and` with the per-element test.
// Accept BOTH a general list (0h) and a homogeneous symbol vector (11h) — (`func;`arg) IPC
// messages (control verbs, .u.sub) are 11h, not 0h, and must still resolve their verb (§7.2).
opName:{[x] $[10h=type x; "query"; (type[x] in 0 11h) and (0<count x) and -11h=type first x; string first x; "msg"]}
verbSym:{[x] $[(type[x] in 0 11h) and (0<count x) and -11h=type first x; first x; `]}

// trustInbound (§5.2): when set, an inbound-parented boundary span is force-sampled — the gateway
// trusts the upstream's intent to be traced and records regardless of the inbound sampled flag,
// keeping the door open for tail sampling. Only applies to a NON-empty extracted context (a real
// inbound traceparent); a root still goes through the head sampler. min over two bools = and.
trustCtx:{[c] $[cfg[`trustInbound] and not isEmpty c; @[c;`sampled;:;1b]; c]}

// .z.ps wrapper — async/update class. Excludes the pathologically hot `upd` verb with a
// single symbol compare straight to baseline (§7.3): "subtract the known-hot set".
wrapPs:{[x]
  if[`upd~$[0h=type x;first x;x]; :hotPs x];
  noteLeak[];                          // §9.1 canary — AFTER the upd early-return (off the hot path)
  ex:extract x;
  c:startK["ps:",opName last ex; trustCtx first ex; `consumer; (enlist`q.verb)!enlist verbSym last ex; ()];
  withSpan[c; runBase[basePs;]; last ex] }

// .z.pg wrapper — sync query class. ParentBased: honors an inbound traceparent, roots
// otherwise. Clean parent→child (the response closes the loop), kind=server (§5.1).
wrapPg:{[x]
  noteLeak[];                          // §9.1 canary at boundary entry
  ex:extract x;
  c:startK["pg:",opName last ex; trustCtx first ex; `server; (enlist`q.verb)!enlist verbSym last ex; ()];
  withSpan[c; runBase[basePg;]; last ex] }

// .z.ph wrapper — HTTP inbound class (true cross-client / zero-config interop). The W3C traceparent
// rides an HTTP HEADER (x[1] is a symbol-keyed header dict), NOT the qIPC envelope, so it has a
// dedicated extractor. ParentBased: honor an inbound traceparent header, root otherwise; kind=server
// (§5.1/§5.2). NB .z.ph has no `value`-style genuine default (its default is q's internal HTTP
// handler), so we only ever wrap a process that ALREADY has a custom .z.ph, and restore THAT on disable.
extractHttp:{[x]
  if[2>count x; :emptyCtx];
  h:x 1;
  tpk:(key h) where `traceparent=`$lower string key h;   // case-insensitive (the W3C header name is lowercase)
  $[count tpk; parseTp h first tpk; emptyCtx] }
httpReq:{[x] $[(0<count x) and 10h=type first x; first x; "/"]}
wrapPh:{[x]
  noteLeak[];
  c:startK["http:",httpReq x; trustCtx extractHttp x; `server; (enlist`http.target)!enlist httpReq x; ()];
  withSpan[c; basePh; x] }

// A2 guard (§7.3/§11): the hot-swap is safe only because handler reassignment happens BETWEEN messages
// on a single input thread. Multithreaded input (negative port) breaks that. Current KDB-X refuses the
// mode outright (`\\p -N` signals "-port disabled" — pinned by tests/test.q), so this is belt-and-braces
// for a build that re-enables it: refuse rather than swap under a possibly concurrent .z.pg.
enable:{[]
  if[enabled; :enabled];
  if[0>system"p"; '"otel.enable: multithreaded input mode (negative port) - handler hot-swap is unsafe without quiesce (spec 7.3 / A2)"];
  basePs::$[`ps in key `.z; .z.ps; (::)];
  hotPs::$[(::)~basePs; value; basePs];   / resolve once: genuine default -> the value verb, else the captured handler
  basePg::$[`pg in key `.z; .z.pg; (::)];
  basePh::$[`ph in key `.z; .z.ph; (::)];
  .z.ps:wrapPs;
  .z.pg:wrapPg;
  if[not (::)~basePh; .z.ph:wrapPh];     // instrument HTTP only if the app already serves it (no value default for .z.ph)
  enabled::1b;
  dbg"enabled (handlers swapped)";
  enabled }

// ============================ opt-in export timer (§8.4) ============================
// The host owns .z.ts: by default the module never touches it, and spans leave only when the buffer
// reaches batchMax or the host calls drain/flush. autoDrain is the opt-in for a host that wants the
// module to drain on a timer: it chains onto the host's .z.ts (host first, then drain), or installs
// {drain[]} and starts \t at cfg`flushMs when no timer runs. It records what it changed and
// stopAutoDrain (also run by disable) undoes exactly that: the same last-in-first-out rule as the
// .z.pg/.z.ps swap, so a .z.ts the host sets after autoDrain is dropped by the undo.
// The wrappers are top-level module lambdas, so the installed .z.ts reaches drain in this namespace.
baseTs:(::);       // the host's .z.ts at autoDrain; (::) = none, restore with \x
autoOn:0b;         // autoDrain is installed
timerOurs:0b;      // autoDrain started \t, so the undo stops it
tsChain:{[f;x] f x; drain[];}
tsDrain:{[x] drain[];}
autoDrain:{[]
  if[autoOn; :autoOn];
  baseTs::$[`ts in key `.z; .z.ts; (::)];
  $[(::)~baseTs; .z.ts:tsDrain; .z.ts:tsChain[baseTs]];
  if[0=system"t"; system"t ",string cfg`flushMs; timerOurs::1b];
  autoOn::1b;
  dbg"autoDrain on (",$[timerOurs; "started \\t ",string cfg`flushMs; "chained onto the running timer"],")";
  autoOn }
stopAutoDrain:{[]
  if[not autoOn; :autoOn];
  if[timerOurs; system"t 0"; timerOurs::0b];
  $[(::)~baseTs; @[{system"x .z.ts"};::;{}]; .z.ts:baseTs];
  baseTs::(::);
  autoOn::0b;
  dbg"autoDrain off (host timer restored)";
  autoOn }

disable:{[]
  stopAutoDrain[];                       // the timer swap is independent of the handler swap below
  if[not enabled; :enabled];
  $[(::)~basePs; @[{system"x .z.ps"};::;{}]; .z.ps:basePs];
  $[(::)~basePg; @[{system"x .z.pg"};::;{}]; .z.pg:basePg];
  if[not (::)~basePh; .z.ph:basePh];     // restore the app's HTTP handler (enable re-captures it next time)
  flush[];
  enabled::0b;
  dbg"disabled (genuine default restored)";
  enabled }

// ============================ canary (§9.1) ============================
// The ambient stack must be empty at boundary-handler entry; a frame present is a leaked span that
// would mis-parent every later span. noteLeak (above) is the ACTIVE canary — wrapPs/wrapPg call it
// at entry to detect+count+reset. assertEmpty stays a pure warn-only probe for ad-hoc checks.
stackDepth:{[] count stk}
assertEmpty:{[] if[count stk; -2 "[otel] WARNING: context stack not empty at entry (",string[count stk]," frames) — leaked span?"]; }

// ============================ public surface (§8) ============================
// Exporter verb is `flush`/`emit`, never `export` (the reserved framework name, §4.4).
// Mutable config is reached only via configure/getConfig (copying-on-export, §4.4).
export:([
  start; end; current; traced;                         / lifecycle + combinator
  setAttribute; addEvent; addLink; setStatus; recordException;
  inject; extract; snapshot; restore;                  / propagation + carry
  enable; disable;                                     / hot-swap toggle
  autoDrain; stopAutoDrain;                            / opt-in export timer on .z.ts (host's choice)
  configure; getConfig; flush; drain; shutdown;        / exporter config + flush
  version;                                             / module version (also the OTLP scope.version)
  startK; withSpan;                                    / lifecycle with kind/attrs/links; run f in a span
  stackDepth; assertEmpty; noteLeak; getStats ])       / §9 canary + leak/export self-observability
