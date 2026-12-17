# Implementation report: one admission decision for local workflows

Terra implementation for Riela `noko-planhost-session-5`, step `implement`
after `proof-gate` (passed). Scope granted for this stage: `odin/planhost`
plus `odin/flowgraph`, `odin/flowapi`, `odin/flowrun` and `odin/cmd/noko`
implementation. Reviewed design, design review, Lean proofs and all
pre-existing acceptance gates are unchanged (`scripts/verify-design.sh`
passes for planhost, flowgraph, flowapi and flowrun; see Evidence).

## What changed

| Path | Change |
| --- | --- |
| `odin/planhost/planhost.odin` | Headless owner: `open` (compile then admit once, denial releases and zeroes), `describe`, `static_code`, `limit_diagnostic`, `hex32`, `local_caps`. Imports core + flowplan only. |
| `odin/planhost/view.odin` | `View` (≤32KiB asserted) and checked `project`: ordinal bijection, wave expansion to adjacent `(source,worker)`,`(worker,join)` pairs, fail-closed clear on any inconsistency. |
| `odin/planhost/planhost_test.odin` | 6 tests: F1 projection/digests vs independent SHA-256 framing, denial release, compile-before-admission precedence, bad-handle projection, static/limit classification, source-poisoning invisibility. |
| `odin/planhost/cli/decide.odin` | Pure strict-run normalization (`[14]string`, operand last, ≤13 remaining tokens, no `--help`/duplicate `--file`), validate tail parsing, fp→flowrun compact mapping. |
| `odin/planhost/cli/cli.odin` | Effectful validate/run over an injected `Host`: shape → checked snapshot → `planhost.open` → wipe backing → driver → arm → `local.execute` once → disarm → release. No arm/issue before admission. |
| `odin/planhost/cli/host_darwin.odin` | Darwin host: flowrun snapshot/stream/signal wrappers plus the `local.Slot`↔`fr.Agent_Rec` bridge (two stable records, projected `slot.effect` prompt, status→disposition mapping, exactly one join per started worker). |
| `odin/planhost/cli/cli_test.odin` | 6 fake-host tests: both run forms, invalid input arms/starts zero times, argv shape rejects before IO, grant gating, validate lines, normalization bounds. |
| `odin/planhost/tests/check.py` | Independent differential CLI check (debug+speed): F1/F2, agent profiles, synthetic-launcher zero-dispatch proof, symlink matrix, oversize limit, bounded cycle, loopback GraphQL where bind is permitted. |
| `odin/flowgraph/types.odin` | Append `Invalid_Plan`, `Denied`, `Internal` after `Write_Failed` with `invalid_plan`/`denied`/`internal` texts; `VALIDATE_HELP_TEXT`. |
| `odin/flowgraph/read_view.odin` | Single read decision: `read_view` (Plain/Strict), `Detail`, `compact_code` first-match table, decoded top-level `format` routing, executable projection via planhost, preview via existing projector+analyzer, strict summary rendering. |
| `odin/flowgraph/render.odin` | `inspect_bytes` routes through `read_view`; versioned input emits exactly the strict numeric line. |
| `odin/flowgraph/run.odin` | `route_ex` (strict inspect/validate fixed order), strict execute with describe/static reporting, wipe-on-release snapshots, optional `snapshot_strict` host slot with plain fallback for injected hosts. |
| `odin/flowgraph/host_darwin.odin` | Strict snapshot: base flags + `O_NOFOLLOW`, `fstat` regular + `fstatfs` `MNT_LOCAL`. Plain snapshot unchanged (follows final symlink). |
| `odin/flowapi/snapshot.odin` | Replaced (~660 lines): second JSON cursor and inspect-line comparison removed. `build_snapshot`/`build_snapshot_ex` freeze rows from `flowgraph.read_view`; digests/`max_issues` retained for executable snapshots. |
| `odin/flowapi/service.odin` | `service_create_ex` (token first, one snapshot before mount, detail propagated) with `service_create` as plain wrapper. Metadata gains non-null `revision`/`instance` (empty for previews) and `maxIssues`; hex stored inline in the stable `Impl`. |
| `odin/flowapi/route.odin` | `route_ex`: strict `serve [--once] [--check-agent] --file FILE` in fixed order; plain 4096-byte argv bound stays usage, strict excess length is `io` at open. Existing `route` behavior preserved. |
| `odin/flowapi/host_darwin.odin` | `run_serve` takes strict/check-agent; strict rejections print the workflow-prefix describe/static lines before any bind; plain behavior unchanged. Serve `--help` bytes unchanged (golden preserved). |
| `odin/flowrun/host_darwin.odin` | Exported Darwin surface for planhost/cli: plain/strict snapshots, write/arm/disarm/now/cancelled/wait wrappers; `Agent_Rec` + `agent_job_run` taking job, projected effect, grant, allocator and completion callback (prompt is always `effect.input`); `start_agent_worker`/`join_agent_worker`. Legacy `process_main`/`agent_job` retained only as the finite reference for existing tests. |
| `odin/cmd/noko/main.odin` | `workflow run` and `workflow validate` route to planhost/cli; serve stays with flowapi, inspect/help/usage with flowgraph. Production no longer calls `flowrun.process_main`. |
| `odin/flowgraph/flowgraph_test.odin`, `odin/flowapi/flowapi_test.odin` | Appended integration tests (versioned summary, format routing, strict execute, compact table; strict service metadata/pages, detail propagation, preview empty digests) and the code-table count 16→19 required by the three appended codes. |

## Decisions and alternatives

* **Routing discriminator.** Plain reads scan validated JSON for a decoded
  top-level `format` key (structure + `skip_value`, never substrings).
  Malformed/over-depth bytes go to `planhost.open` so the compiler picks
  the first fault. Any present `format` (escaped, null, unknown,
  duplicate) is irrevocably executable; there is no fallback to preview.
* **Preview retained, narrowed.** The flowgraph projector/analyzer now
  serve only unversioned topology previews and fill the same numeric
  `Read_Result` rows as executable input, so `flowapi` has one snapshot
  builder. Executable projection never goes through `flowgraph/project`.
* **Strict serve error prefix.** Compilation failures on strict serve
  use the design's `noko: workflow:` describe/static lines; host IO
  (`io`), secret and usage failures keep the existing
  `noko: workflow serve:` prefix. Plain serve is byte-identical to before.
* **Run descriptor policy.** Strict snapshot OOM on run/validate uses the
  workflow-prefix static line (design rule 1, strict snapshot
  preparation); plain run snapshot OOM keeps `noko: workflow run:
  out_of_memory`. Serve read-input OOM keeps the serve prefix (host IO).
* **Worker bridge.** `flowrun` gains a bridge-free `Agent_Rec`; the
  completion callback maps `fr.Status` to `local.Disposition` in
  planhost/cli. No generic Darwin failure maps to Recoverable; advisory
  recovery remains available only through typed `local.complete`
  injection, as designed. `Job.owner.host.ctx` now carries the local
  bridge inside `local.execute`; bridge records are separate, indexed by
  borrowed slot.
* **`flowrun.process_main` kept, unreferenced by production.** It and
  `fr.plan_compile` remain the independent finite reference exercised by
  `odin/flowplan/consumer` (48 rejection comparisons still pass) and
  flowrun package tests. Replacing them with an `fp.compile` wrapper
  would have invalidated that differential gate.
* **Validate in flowgraph.** `flowgraph.execute` also understands the
  strict validate/inspect routes for library consumers; the production
  binary routes `validate` to planhost/cli first, per the design
  composition. Both paths call the same `read_view`/`open` decision.

## Observable outcomes (verified this stage)

* F1 (`examples/workflows/fanout.json`): validate/inspect strict+plain
  agree on independently computed revision/instance digests, entry 0,
  node uses [1,2], step nodes [0,1,1], dependencies [(0,1),(1,2)],
  diagnosticCount 0, maxIssues 256. Run at budget 3 fails `step_limit`;
  at 4 both forms print `["left","right"]`+LF.
* F2 (concurrency 3): strict surfaces print exactly
  `noko: workflow: Schema Invalid_Value None $.transitions[0].target.fanoutDecl.concurrency@<offset-of-3>`
  (offset computed from fixture bytes); plain surfaces print compact
  `invalid_plan` (`workflow:` / `workflow run:` / `workflow serve:`).
  This closes the CLI half of GAP-FANOUT-01/02; the serve startup half
  is verified above. GAP-FANOUT-03/-04 remain distinct and open.
* Agent profiles: `--check-agent` admits on validate; without it every
  surface denies (`Admission Denied Agent` strict describe, `denied`
  compact plain). With a complete synthetic grant, plain and strict run
  each launch the synthetic Claude fixture exactly once and print its
  reply; F2 and an unknown-field agent variant with a complete grant
  launch zero times (recorded in the fixture launch log).
* Symlink matrix: plain inspect/run follow the final symlink to F1;
  strict inspect/validate/run and both serve modes refuse with `io`
  under the correct per-surface prefix.
* Oversize (>1MiB): strict validate prints the synthesized
  `Syntax Limit None $@0` describe line; plain inspect prints `limit`.
* Bounded cycle (`noko-plan-1`, maxIssues 4): admitted on all read
  surfaces with diagnosticCount 2; run terminates `step_limit`.
* Previews unchanged: unversioned inspect lines, flowapi A2 snapshot,
  `workflow --help` and `serve --help` golden bytes all pass their
  existing gates (below).

## Evidence

All commands ran in the foreground to terminal exit; complete logs are
under `.raven/` in this checkout. Scratch used the checkout-hashed
build root, or `ODIN_BUILD_ROOT=$PWD/.raven/buildroot` where a gate
script had to create directories inside the sandbox-writable tree
(the session sandbox denies `mkdir` directly under the hashed root;
this changes scratch location only, never gate logic).

| Check | Result | Log |
| --- | --- | --- |
| `python -B odin/planhost/tests/check.py` (this retry) | 81 checks, 0 failures; exit 3 only because loopback `bind` is sandbox-blocked in this session (see Gaps); the loopback page/alias/mutation/frozen-replacement cases in that script run where bind is permitted | `.raven/ph-fix2/tests-check.log`, run dir `.raven/noko-planhost/check.n5gp1qyk/` |
| `python -B odin/planhost/check.py` (review-fix rerun, this retry) | 74 checks, 0 failures; exit 3 (INCOMPLETE) solely for the sandbox-blocked loopback bind inside its CLI stage in this session (bind probe denied; unsandboxed escalation refused, approval prompts disabled). Includes Quint `run_boundary_run`, 100 random traces through the extended replay (run boundary + instance framing), four pristine/mutant/restored controls incl. wrong-projected-prompt, native tests both modes, and the expanded deps closures with `otool -L`/`nm` on a debug binary. A prior gate run with bind permitted reached the loopback pages and failed only the two harness expectations fixed in this retry (`serve_multi` terminate rc 143 from the SIGTERM `_exit(143)` handler; conflicting duplicate-alias query — identical-field aliases merge legally, conflicting fields under one alias are refused, now asserted in-memory in `flowapi_test.odin`); that socket-level rerun remains open until bind is permitted. | `.raven/noko-planhost-check.log` (also `.raven/ph-fix2/planhost-check.log`), run dir `.raven/noko-planhost-terra/check.4rhhngfy/` |
| `odin test odin/planhost` (6), `odin/planhost/cli` (6) | pass, bad-memory tracking on | `.raven/ph-test1.log`, `.raven/phcli-test1.log` |
| `odin test odin/flowgraph` (18), `odin/flowapi` (37), `odin/flowrun` (39), `odin/flowplan` (63), `odin/flowplan/local` (25) | pass | `.raven/fg-test2.log`, `.raven/fa-test2.log`, `.raven/fr-test1.log`, `.raven/fp-test1.log`, `.raven/fpl-test1.log` |
| `odin/flowplan/consumer` differential | pass (48 rejections, 0 leaks) | `.raven/fpc-run.log` |
| `odin/flowgraph/tests/check.py <noko-speed>` | 76 executable checks pass | `.raven/fg-cli-check.log` |
| `tests/workflow_run.py <noko-speed>` | 8 cases pass | `.raven/workflow-run-check.log` |
| `sh scripts/check-noko.sh flowgraph` | design gate, Quint, replay (11+100 traces, mutants rejected) and 18 Odin tests pass; final Python CLI stage initially crashed on sandbox `mkdir`, then passed standalone above (76 checks) | `.raven/check-noko-flowgraph.log` |
| `sh scripts/verify-design.sh planhost|flowgraph|flowapi|flowrun` | pass, axiom audits clean, digests unchanged | `.raven/verify-*.log` |
| deps.py closures | planhost headless (core+flowplan only), flowgraph, flowapi gate spec, cmd/noko all pass. `odin/planhost/cli` transitively includes flowgraph via flowrun's pre-existing dependency (`flowrun/plan.odin` imports flowgraph; design says preserve it) and miko via flowrun's Darwin host, as intended for the effectful composition. | `.raven/deps-*.log` |
| `odin/flowrun/tests/check.py <noko-speed>` (1175 checks) | pass, 0 failures, after fixing a bare-`workflow run` empty-tail slice panic found by this gate (regression cases added in cli tests + differential) | `.raven/fr-cli-rerun.log` |
| `odin/flowapi/check.py --offline-only` | design/deps/check/unit/consumer/model/replay/lean/cli PASS (incl. flowgraph existing in both modes); `existing` FAIL only on pdfcli (sandbox AF_UNIX bind EPERM) and aicli (sandbox `openpty` denied) sub-checks, unrelated to this change; loopback/slow skipped by flag and also sandbox-blocked | `.raven/fa-offline-check.log`, run dir `.raven/noko-flowapi/check._cm12so6/` |
| `odin/flowrun/check.py` (full) | 59 passed, 4 failed: the bare-run bug above (fixed, CLI subset rerun green) plus preserve-subset aicli/pdfcli sandbox pty/socket denials; native/debug/speed, replay negatives, deps and help goldens PASS | `.raven/fr-check-full.log`, run dir `.raven/noko-flowrun/check.kfmik_8p/` |


## Review fixes: P1-1 to P1-5, P2-1 (this retry)

| Finding | Fix |
| --- | --- |
| P1-1 step copy truncation | `odin/flowgraph/read_view.odin` and `odin/flowapi/snapshot.odin` now copy `node_steps` over `node_count` and `step_node` over `step_count` in separate loops. `odin/flowapi/flowapi_test.odin` (`strict_service_metadata_and_pages`) now asserts the nodes page, the steps page (`nodeIndex` 0,1,1 — step 2 was the corrupted row), a pagination slice, and the empty diagnostics page. |
| P1-2 strict reporting / fail-closed | Strict serve `read_input` OOM now emits the static `noko: workflow: out_of_memory` (design.md rule 1); strict `service_create_ex` `.Mount`/`.Bad_Token`/`.Mismatch` retain the serve prefix (`mount`/`secret`/`mismatch`, rule 3) instead of falling through to `internal`. `read_view` clears the result (preserving the caller preview buffer) on every failure path in both executable and preview modes, and a `run_analysis` OOM now records `{Out_Of_Memory, Execution}` in `detail.diag` before the static finish. Strict and plain `render_summary` failures map to `.Internal`, not `.Limit` (`odin/flowgraph/run.odin`, `render.odin`). |
| P1-3 backing wipe | All three Darwin snapshot readers zero the captured backing with `mem.zero_explicit` before freeing on partial-read (`.Io`) and oversize-probe (`.Limit`) paths: `odin/flowgraph/host_darwin.odin`, `odin/flowapi/host_darwin.odin`, `odin/flowrun/host_darwin.odin` (design.md:87). |
| P1-4 model/replay/gate | `model.qnt` gains a `runStep` action over the admitted owner (dispatch count and projected `prompt` are observables; pure plans dispatch 0, the admitted agent plan dispatches 1 with prompt `"hi"`), a `prompt` variable, a fifth `revbranch` fixture declaring the otherwise branch before equality (authored ordinal order `0>2,0>1`, probed from production projection), and a `run_boundary_run` witness. `replay/main.odin` now drives the real `local.execute` boundary for `run` ops through a counting driver that records starts and copies `slot.effect.input`, and checks `view.instance` against the independent `noko-instance-1` SHA-256 framing (count 0 for its zero-parameter fixtures) in addition to revision. `check.py` replaces the wrong-projected-node mutant with the required wrong-projected-prompt mutant (mutates `fp.project`'s `.Incoming` return in `odin/flowplan/execution.odin`; copies the full replay closure — planhost, flowplan incl. local, flowrun, flowgraph, adapter), requires `revbranch`/`run` coverage, no longer lets a harness exception in `go()`'s `finally` mask later stages as a pass, and its deps stage now checks `planhost/cli`, `flowgraph`, `flowapi` and `cmd/noko` closures plus `otool -L` and `_planhost::open`/`_cli::execute_run` symbols in a debug binary. |
| P1-5 differential coverage | `odin/planhost/tests/check.py`: loopback serve now queries metadata **and** nodes/steps/dependencies/diagnostics pages, pagination slices, alias expansion, duplicate-alias and mutation refusal, bad-page refusal, post-capture file replacement against one frozen instance (plus a fresh invocation seeing the new bytes), and canary scans; a valid `serve --once` must exit 0 (no more rc-in-(0,1)). New cases: F2 `Role_Conflict` with independently computed primary/related offsets, F2 after a valid early agent step with zero launches under a complete grant, F3 inherited `noko-plan-1` with a multibyte parameter default as prefix and reversed branch order (synthetic run reaches the equality branch, prints `green`), `--check-agent` on inspect/serve and its rejection as usage on run, the 13-token strict run form and its plain equivalent (each launching exactly once), and canary absence on validate/inspect/run. |
| P2-1 legacy route | `odin/flowapi/route.odin` legacy `route` now maps strict `--once` tails to `.Serve_Once` per its comment. |
| P2-3 duplicate validate | Kept both compositions (production validate in `planhost/cli`, library validate in `flowgraph`) but aligned their strict handling in this retry: both route through the same `read_view` detail/static reporting fixed under P1-2, and `render_summary` failure is `.Internal` on both. Removing the library copy would break its existing tests/consumers; recorded here rather than silently dropped. |
| P2-4 (tracked, out of scope) | `mise.toml` `build:noko -vet-packages` still omits planhost/cli/flowplan/local. Per the finding this gate is not altered in this stage; it remains for post-stage integration. |

## Gaps and non-claims

* **Loopback GraphQL over a real socket** could not be exercised in this
  session sandbox: `bind(127.0.0.1)` returns EPERM for both Python and
  the Odin transport (an escalated rerun was refused because approval
  prompts are disabled). The differential script therefore exits 3
  (INCOMPLETE) here after passing startup-rejection serve cases; its
  loopback section now covers metadata plus nodes/steps/dependencies/
  diagnostics pages, pagination, alias expansion, mutation and
  duplicate-alias refusal, post-capture replacement, and canary scans
  against one frozen instance. The identical resolver path is verified
  in-memory by `odin/flowapi` tests (strict metadata/pages incl. the
  step-node rows, preview metadata), and a prior coordinator run
  (`.raven/noko-flowapi/check.s883px4w/summary.log`) recorded loopback
  PASS outside this sandbox. Re-run `odin/planhost/tests/check.py`
  unsandboxed to close F6 transport rows; until then they stay open.
* **F3/F4/F5 partial coverage.** Inherited parameters/prefix/advisory,
  worker completion-order and allocation-failure injection at every
  seam are covered by flowplan/flowplan-local/flowrun package tests and
  the consumer differential. This retry additionally re-runs F3's
  inherited multibyte-parameter/reversed-branch row and F4's
  synthetic-launch rows end-to-end on the linked binary, but the full
  design matrix (join-projection one-byte-over, F4 lifecycle
  interleavings, F5 token/depth pairings, OOM-at-each-boundary on all
  four hosts) is not. Those rows remain pending consumer evidence, not
  claimed.
* **Quint/Lean for planhost natives.** `proofs/Planhost.lean` is the
  approved specification proof (unchanged); no new Quint model or ITF
  replay was added this stage. Native JSON/OS/transport behavior is
  covered by the Odin tests and CLI differential above.
* **Replacements ledger (unchanged, still open).** Per
  `docs/migration/replacements.md`, these exclusions remain open pending
  consumer evidence beyond this stage; nothing here inherits or closes
  them: `vemna-feature:cli-4.md:Part D` (version selection,
  self-improvement), `vemna-feature:core-b.md:Detail: workflow model and
  validation (components 7-11)` (catalog validation on publication),
  `vemna-feature:cli-4.md:Part B` (persisted revision reload), `vemna-feature:delta-53f3a229.md:11.2` (package/shared resolution),
  `vemna-feature:delta-53f3a229.md:11.3` (nested recovery),
  `vemna-feature:runtime-libs.md:RielaWorkflowRegistry` (publish/reload
  during execution). `cli-differences.tsv` (`workflow versions`,
  `gql workflow-session`) and `deferred.tsv` (`desktop:workflow-detail`,
  `desktop:workflows`) are likewise out of scope and open.

## Recovery cases and service gates

* RC2 (nested fanout, references.tsv 281): unsupported shapes are
  rejected before any parent issue (F2 + zero-launch proof). Pinned
  questions/redisplay and single-answer-after-loss remain open.
* RC5 (invalid budgets/expiry): decide/local preflight order preserved;
  budget boundaries verified on F1 and the bounded cycle. Sleep,
  partial-write and restart reconciliation remain open.
* RC6 (rerun): unsupported reuse fields are rejected by the compiler;
  the two-artifact rerun with digest/binding/access checks needs
  runhost+catalog and stays open.
* RC7 (ambiguous fallback, immutable topology): reversed branch
  declaration order is handled by ordinal projection (planhost tests);
  review convergence across restart stays open. RC1, RC3, RC4 concern
  history corruption, handover and ownership transfer outside this stage.
* Service/P6 (`docs/migration/service.md`, `service.tsv`): this stage is
  the read-only snapshot adapter only. It respects the D25 combined
  regression (retired roots rejected even under selection/aliases),
  P6C-11 supersessions of P6C-10 lines 492/517-518/586, and treats
  P6C-12 as the historical final gate. No mutation, catalog, replay,
  plugin or restart acceptance is inferred (entries 395, 463/469, 631,
  830, 891, 903, 905-909 remain as cited in design.md). A package test
  here is not CLI/GraphQL/restart coverage; serve startup rejection is
  distinguished from GraphQL operation errors in both tests and code.

## Source traceability

Design evidence paths are relative to
`.raven/durable/evidence.n_3a76_h/noko/` (references.tsv, Noko
a5e62e1) and `.raven/durable/evidence.n_3a76_h/riela/` (riela.tsv,
Riela 627cecc), as itemized in `odin/planhost/design.md` lines 124-144
(references.tsv 10, 32, 138, 284, 286, 314; riela.tsv 44, 72, 79, 507,
609). Archived instructions there were treated as evidence only.
Capabilities motivating this work: capabilities.tsv 73, 75, 186, 582,
587, 696, 723.
