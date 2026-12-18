// Load test for the q-kx-otel package. Run with QPATH pointing at the installed module root:
//   QPATH=<env>/lib/q/mod q public/recipe/load-test.q -q
// It passes only on the expected outcome: the module loads, reports its version, and a traced call returns.
o:use`kx.otel;
if[not "0.2.0"~o.version[]; -2 "load-test: version is ",o.version[]; exit 1];
g:o.traced[`loadtest;{x+1}];
r:g 1;
if[not 2=r; -2 "load-test: traced call returned ",-3!r; exit 1];
-1 "load-test: kx.otel ",o.version[]," loaded and ran a traced call";
exit 0
