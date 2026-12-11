# CUTOVER-10L: Residual Failure Triage and Cross-Plan Verification

**Status**: Ready
**Plan ID**: IMPL-10L
**Design Reference**: design-docs/specs/design-verification-cutover.md, sections 5.2.5, 5.2.6
**Depends on**: IMPL-10A, IMPL-10B, IMPL-10C, IMPL-10D, IMPL-10E, IMPL-10F, IMPL-10G, IMPL-10H, IMPL-10I, IMPL-10J, IMPL-10K
**Created**: 2026-12-11

## Intent and context

Second wave. Group E tests failed in a heavily loaded full run; some are load
flakes, some are JSON order, some are unexplained. Running them before the
first-wave fixes would waste attempts, so this plan waits for those plans.

**Non-goals**: no change to a load-flake test; no weaker assertion, timeout or
budget; no `noko-audit` or `noko-parity` work.

## Disposition rule

Run each test alone, in both lanes, when no other cargo job of this run is active.
Log each attempt, including failures: command, exit status, log path, `uptime`
load average. Rerun once after any first failure. A failure is **repeatable** when
it happens twice in a row in one lane. Apply the first matching row:

| Outcome | Disposition |
|---|---|
| Repeatable failure feature-on only, with a logged feature-off pass | JSON-order defect: fix under the JSON rule |
| Any other repeatable failure | Find the root cause and fix it |
| No repeatable failure and a logged pass in **each** lane | Load flake: close, no change |
| Anything else | Open: rerun, then report as unmet |

A pass in one lane never closes the other.

## Tasks

### TASK-1: Cross-plan verification (both lanes)

| Package | Test | Fixed by |
|---|---|---|
| `noko-formal-harness` | `interop_history` `captured_history_chunks_and_bundle_digest_replay` | 10B |
| `noko-adapter` | `git_commit_host::tests::synthetic_port_reaches_discovery_and_rejects_forgery` | 10C, 10E |
| `noko` | `composition::execution::tests::cross_workflow::coverage::an_unsettled_gate_call_records_its_review_receipt` | 10A |
| `noko` | `...::coverage::resume_publishes_the_call_of_a_staged_review_gate` | 10A |

If a `coverage` test still fails with SESSION_CONTROL_UNAVAILABLE, trace it from
`crates/services/noko-graphql/src/execution/launch.rs`.

### TASK-2: Unexplained tests (do these first)

| Package | Test | Lead |
|---|---|---|
| `noko-adapter` | `registered_web_collect_dispatches_authored_synthetic_request` | "plugin process failed": run the plugin binary directly and read its stderr |
| `noko-server` | `official_web_collect_uses_catalog_authority_and_authenticated_action` | The same |
| `noko-notion-reader` | `wire_tests::download_dispatch_fetches_native_file_without_notion_credentials` | `bins/noko-notion-reader/src/wire_tests.rs` |
| `noko-notion-reader` | `wire_tests::find_child_page_dispatches_paginated_authenticated_requests` | The same |
| `noko` | `run_apple_container` `positive::run_apple_admitted_fake_cli_reaches_container_launch` | `tests/run_apple_container/positive.rs` |
| `noko-server` | `legacy_riela_headers_are_not_honored` | `crates/services/noko-server/src/tests.rs` |

### TASK-3: Suspected load flakes

| Package | Test |
|---|---|
| `noko` | `serve_starts_enabled_topic_and_joins_on_cancellation` |
| `noko` | `bot_host` `ephemeral_host_runs_send_to_completion` |
| `noko-ai-agents` | `proc_lineexchange` `actual_stream_limits_enforced` |
| `noko-ai-agents` | `codex_driver` `session::oversized_stdout_fails_closed_and_reaps_session` |
| `noko-orchestrator` | `task_pool` `slow_dispatch_does_not_block_heartbeat_or_submission` |
| `noko-mesh` | `transport` `stalled_artifact_finish_times_out_and_releases_priority_gate` |
| `noko-publicweb` | `overlapping_regions_charge_one_shared_work_budget` |
| `noko-formal-harness` | `tier1` `replay_available_vectors` |

`tier1` keeps its 600 s limit and full case set: never raise, reduce or skip. Its
lane filter is `binary(tier1) & test(replay_available_vectors)`.

Then run the full formal gate once: `NOKO_FORMAL_ORACLE=1 mise run formal:test`,
expecting exit 0. Its `formal:oracle-build` dependency runs `lake build` in
`formal/` and may write `formal/.lake/`. Per the 2026-12-12 amendment below, that
generated output is an IMPL-10L write path and artifact root for this wave. The earlier run stopped with 51 of 260 tests unrun, so new
failures are possible; apply the disposition rule to each. If only tests closed as
load flakes fail, rerun those tests, not the suite.

### TASK-4: `perf_budgets`

Needs a release `noko` built from the commit under test, once per lane. None
exists and this run forbids `--release`. Do not build one, do not use a dev or
older binary, and do not count a skipped run as a pass. Record it as open, pending
`design-docs/user-qa/pending-cutover-performance-evidence.md`.

## Fix scope

`writePaths` holds the test and entry files most likely to carry a root cause. The
expected outcome for most tests is no edit at all. If the root cause is in another
production file, log an amendment request with file, symbol, evidence and the
proposed change; serial reconciliation assigns it. A test may be changed only when
the test itself is wrong, with the reason in the progress log.

## Verification

The disposition runs are the verification. After a fix: both lanes of that test,
then clippy for the edited crate.

## Shared Contract (binding, read first)

Follow `impl-plans/active/cutover-10-shared-contract.md`: the JSON rule, worker
rules, lane commands and invariants. In short: edit only this plan's
`writePaths`, no git writes, no `cargo fmt`, evidence under
`target/CUTOVER-FIX/impl/IMPL-10L/`.

## Progress Log

The worker appends the disposition table, file hashes, commands with exit status
and log path, and amendment requests.

| Session | Work done | Evidence |
|---|---|---|
| 2026-12-11 | Plan created | - |
| 2026-12-12 | Began TASK-2; stopped at formal generated-output ownership boundary. No Rust files changed. | `tmp/cutover-10-p10-repair/IMPL-10L/` |

| Package | Test | Off-lane log | On-lane log | Load average | Disposition |
|---|---|---|---|---|---|
| noko-adapter | registered_web_collect_dispatches_authored_synthetic_request | `tmp/cutover-10-p10-repair/IMPL-10L/task2-web-off.log` (1 passed, exit 0) | Not run | 4.47, 4.36, 5.05 | Open; both lanes required |
| All other TASK-1, TASK-2 and TASK-3 tests | As listed above | Not run | Not run | Not recorded | Open |
| noko | perf_budgets | Not run | Not run | Not recorded | Open: matching release binaries are unavailable and release builds are forbidden; see `design-docs/user-qa/pending-cutover-performance-evidence.md` |

**Amendment request:** `NOKO_FORMAL_ORACLE=1 mise run formal:test` depends on
`formal:oracle-build`, which invokes `lake build noko-oracle` in `formal/` and
can write `formal/.lake/`. That directory is owned by IMPL-10J and is not an
IMPL-10L artifact root or write path. Obtain a checkpoint amendment authorizing
this generated output, then run the remaining isolated lanes and formal gate.
The existing oracle binary does not prevent the task dependency from rebuilding.
Plan file before this entry: SHA-256
`3513a2836346b85895cd8b64cc94741c715791225b4d6ff7258e16eaedb5cf41`.

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 1)

Blocker: `formal:test` depends on `formal:oracle-build` (mise.toml), which runs
`lake build` in `formal/` and can write `formal/.lake/`. Before this amendment
that directory belonged only to IMPL-10J.

Decisions:

1. `formal/.lake` is added to the IMPL-10L `writePaths` and `artifactRoots` in the
   dispatch manifest. It is git-ignored oracle build output: the runtime records a
   digest and count manifest for it, not its content. IMPL-10J declared the same
   artifact root in wave 1. IMPL-10J is accepted, and IMPL-10L depends on it, so
   the two declarations never run in the same wave and no write clash is possible.
2. Only the `lake build` triggered by `mise run formal:test` (through
   `formal:oracle-build`) may write `formal/.lake/`. Do not delete, clean or
   hand-edit anything in `formal/.lake/`. Do not edit any authored file under
   `formal/` (Lean sources, `lakefile`, `lake-manifest.json`, toolchain).
3. `mise.toml` is read-only for this plan. It is cited only to show the task
   dependency. Do not edit it, and do not bypass `formal:oracle-build`.
4. No contract or design change. The design is unchanged and no other plan's
   ownership changes.

Resume: run the remaining TASK-1 to TASK-3 lanes, then the formal gate. Begin
with the feature-on lane of
`registered_web_collect_dispatches_authored_synthetic_request`. Record each
command's exit status and log path under `tmp/cutover-10-p10-repair/IMPL-10L/`.
After the formal gate, record `formal/.lake/build/bin/noko-oracle` (SHA-256, or
"rebuilt" or "unchanged") in the progress log.

## Done criteria

- [ ] The progress log has a table: package, test, off-lane log, on-lane log, load average, disposition
- [ ] All TASK-1 tests pass in both lanes, or the remaining cause is recorded
- [ ] Every TASK-2 and TASK-3 test is closed by a rule row or explicitly reported open
- [ ] `formal:test` exits 0, or every failing test has a logged disposition
- [x] `perf_budgets` is recorded as open with its reason
- [x] No load-flake test or timeout was edited
