# Independent test status: planhost (Terra, stage `test`)

Scope: `odin/planhost` admission decision and its production consumers
(`planhost/cli`, plus the linked `cmd/noko` surfaces exercised through
the existing differential script). Reviewed design, proofs and gates
unchanged; `proofs/Planhost.lean` is hashed by `check.py`, never written.

## What was added this stage

| Artifact | Coverage |
| --- | --- |
| `terra_test.odin` | Allocation sweep over production `open` (each allocation failed in turn: nil owner, `Out_Of_Memory`, `static_code`, zero live allocations); duplicate-key related location preserved through `describe`; exact schema-fault text; unversioned bytes rejected by the strict decision; oversize equivalence with `limit_diagnostic`; projection idempotence and owner independence across release; Lean boundary vectors pinned natively (bounds, `hex32` short-buffer atomicity, zero-diagnostic describe, static precedence, `local_caps` single bit). |
| `cli/terra_cli_test.odin` (+ two `Fake` fields in `cli_test.odin`) | Snapshot `io`/`limit`/`out_of_memory` per strict and plain prefix on run and validate; arm failure after admission starts and joins nothing; write failure on the success path (exit 1, exactly one dispatch for the granted agent); oversize operand path is `io` before any snapshot; compile allocation failure through `execute_run` reports the static line strict and the compact code plain, with zero arms/starts. |
| `model.qnt` | `init`, `step` (`open`/`project`/`release`/`run`), independent `safe`, and named `rejection_run`, `denial_run`, `publication_run`, `wave_run`, `run_boundary_run` witnesses over four surfaces, two profiles, and fanout/agent/schema/duplicate/reversed-branch fixtures. The `run` action crosses the `local.execute` boundary: dispatch count and projected prompt are observables. |
| `replay/main.odin` | Drives production `ph.open`/`ph.project` and, for `run` ops, `local.execute` through a counting driver (records starts, copies the projected prompt from `slot.effect.input`) from decoded inputs only; compares surface/fixture/profile, publication, diagnostic classification with related flag, entry, ordinal edge rows, step-node rows, node uses, issue ceiling, BOTH digest identities against independently computed SHA-256 framing (revision and instance), dispatch count, and projected prompt. |
| `check.py` | Strict gate (exit 0 only on a complete pass; 3 when only a sandbox-blocked stage is incomplete; 1 on any failure): approved digests, pinned tools, Lean proof + axiom audit, Quint check/test/run, 100 seeded random traces, replay in both Odin modes, four isolated pristine/mutant/restored controls, native tests in both modes, dependency closure, and the CLI differential including loopback GraphQL where bind is permitted. |

Mutant controls (predicted field mismatches, verified pristine →
mutant → restored for each): admission bypass (`plan`, `published`,
`diag`, `entry`, `edges`, `stepNodes`, `nodeUses`, `maxIssues`,
`revTag`), swapped wave endpoint (`edges`), lost related location
(`hasRelated`), and wrong projected prompt (`prompt`: `hi` →
`wrong-prompt`, mutating `fp.project` in `odin/flowplan/execution.odin`
through the real `local.execute` boundary in replay).

## Results

Independent test-stage rerun (this workspace): the same foreground gate
reproduced exit 3 with 74 checks and 0 failures, incomplete solely for
sandbox-denied loopback `bind` (direct probe: sandboxed bind fails
`Operation not permitted`; unsandboxed escalation was refused because
approval prompts are disabled, so the loopback rows stay open).
Complete log: `.raven/test-retry/check.log`, copied to
`.raven/noko-planhost-check.log`; summary:
`.raven/noko-planhost-terra/check.27nh9be9/summary.log`. Independent
package reruns outside the gate also passed: flowapi 37, flowgraph 18
and planhost 13 tests (`odin test -vet -debug` with bad-memory tracking;
logs `.raven/test-retry/flowapi-test.log`, `flowgraph-test.log`,
`planhost-test.log`). Source spot-checks confirmed the P1-1 separate
copy loops, P1-2 clear-on-failure/`Internal` mapping and serve-prefix
retention, P1-3 `mem.zero_explicit` on all three Darwin readers, and
the P2-1 legacy-route mapping.

Fresh test-stage rerun (this session, foreground to terminal exit):
`odin/planhost/check.py` → exit 3, 74 checks / 0 failures, INCOMPLETE
solely for sandbox-denied loopback `bind` (direct probe denied;
unsandboxed escalation refused, approval prompts disabled); complete
log `.raven/ph-test3/planhost-check.log` (copied to
`.raven/noko-planhost-check.log`), run dir
`.raven/noko-planhost-terra/check.1bzkwgqc/`.
`odin/planhost/tests/check.py` → exit 3, 81 checks / 0 failures, same
sole blocker (log `.raven/ph-test3/tests-check.log`; its `FAIL` lines
are the expected-exit-1/2 rows the harness then marks `ok`).
Independent package reruns pass: flowapi 37, flowgraph 18, planhost 13
(`.raven/ph-test3/{flowapi,flowgraph,planhost}-test.log`), and
`scripts/verify-design.sh` passes for planhost/flowgraph/flowapi/
flowrun (`.raven/ph-test3/verify-*.log`). Spot-checks re-confirmed:
no `process_main`/`plan_compile` reference under `odin/cmd/noko` or
`odin/planhost/cli`, separate node/step copy loops, `mem.zero_explicit`
in all three Darwin readers, `render_summary` failure → `.Internal`,
legacy strict `--once` → `.Serve_Once`, conflicting-alias refusal
asserted in-memory, and `serve_multi` terminate accepting rc 143.
INCOMPLETE is not a pass; the loopback socket rows stay open.

Foreground run `python3 -B odin/planhost/check.py` (review-fix retry,
this session): 74 checks, 0 failures, exit 3 (INCOMPLETE) solely because
this sandbox denies loopback `bind` (probe denied; unsandboxed
escalation refused, approval prompts disabled) — the CLI differential
inside the `cli` stage passed its 81 checks and skipped only the
GraphQL section, whose new page/alias/mutation/frozen-replacement
cases run where bind is permitted. Complete log:
`.raven/noko-planhost-check.log` (copy `.raven/ph-fix2/planhost-check.log`);
per-stage summary: `.raven/noko-planhost-terra/check.4rhhngfy/summary.log`.
A prior bind-permitted gate run failed only two harness expectations
since fixed here: `serve_multi` terminate now accepts rc 143 (SIGTERM
handler `_exit(143)`) and the duplicate-alias case now uses conflicting
fields under one alias (`x: metadata{...} x: nodes{...}`), refused with
errors and no data — identical-field alias merging is legal GraphQL
field merging; the conflicting-alias refusal is also asserted
in-memory in `odin/flowapi/flowapi_test.odin`
(`strict_service_metadata_and_pages`, 37 flowapi tests pass,
`.raven/ph-fix2/flowapi-test2.log`). The socket-level rerun of those
two rows stays open until bind is permitted. Native
suites: planhost 13 tests and cli 12 tests in both debug and optimized
modes with bad-memory tracking. (An earlier retry run exposed two harness
bugs since fixed in `check.py` itself: `go()`'s `finally` return masked a
mutant-stage crash as exit 0, and the mutant vendor symlink lacked its
parent directory; both are fixed and the stage now records harness
exceptions as failures.) INCOMPLETE is not a pass.

## Still open (not claimed by this stage)

* Loopback GraphQL transport rows if the run sandbox denies `bind`:
  re-run `odin/planhost/check.py` unsandboxed to close them.
* F3/F4/F5 design rows beyond the fixtures above (inherited parameters
  and prefixes, worker completion order under the real Darwin host,
  token/depth pairings, join-projection one-byte-over) stay pending
  consumer evidence; package tests are not CLI/GraphQL/restart coverage.
* Recovery cases RC2/RC5/RC6/RC7 keep the limits recorded in
  `implementation.md`; RC1/RC3/RC4 are outside this stage.
* Replacements ledger (`vemna-feature:cli-4.md:Part D`,
  `core-b.md` components 7–11, `cli-4.md:Part B`,
  `delta-53f3a229.md:11.2/11.3`, `runtime-libs.md:RielaWorkflowRegistry`),
  `cli-differences.tsv` (`workflow versions`, `gql workflow-session`)
  and `deferred.tsv` desktop workflow rows remain open; no exclusion
  is inherited or closed here.
* Service/P6: this stage exercises the read-only snapshot adapter and
  its startup rejection only; no mutation, catalog, replay, plugin or
  restart acceptance is inferred.

Only the command and review gates can accept the stage.
