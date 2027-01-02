# Standalone node execution integration notes

## What changed

* `odin/noderun` is the pure core. It parses, admits, builds the plan, decides the one create and projects the result.
* `odin/noderun/host` owns argv input files, scratch staging, signals and output. Targets other than Darwin refuse.
* `odin/runhost/standalone_darwin.odin` is the one new shared operation. Existing launch and execute behavior is unchanged.
* `odin/cmd/noko/main.odin` has the exact `node run` and `rrun` hook before fallback.
* `mise.toml` adds `verify:single-node-execution` and lists it once in the test aggregate.
* Proof, model, replay and tests are under `odin/noderun` and `tests/single_node_execution`.

## Merge points

A sibling owns `node list` and `node search`. Keep both guards. The order between them does not matter.

## Gaps on this checkout

* Only `literal`, `pass` and `fail` run. Agent, installed, plugin and external nodes are refused.
* Mock scenarios, nonempty env, explicit sandbox modes and sandbox timeouts are refused.
* The state root must be given by `NOKO_STATE_DIR`. Nothing provisions it.
* No registered node database or arbitrary bundle execution exists.
* The Lean proof covers the two decisions only. It does not cover storage.
* The host barrier tests are injection tests. The CLI check does not inject faults.

## Status

No command has been run against these sources. The pinned toolchain was not available to the author.
