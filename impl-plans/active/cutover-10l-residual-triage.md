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

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 2)

Blocker: `legacy_riela_headers_are_not_honored` fails repeatably (feature-off,
`tmp/cutover-10-p10-repair/IMPL-10L/legacy_riela_headers_are_not_honored-off-retry3-2.log`,
panic at `crates/services/noko-server/src/tests.rs:204`, where the test expects `.err()`
but the call returns `Ok`). Two design documents disagree:
`design-docs/specs/design-server-cli-bots-ask.md:162` accepts the legacy alias, while
`design-docs/specs/design-riela-cleanbreak-audit-checklist.md:99` (P6-06) says the
`x-riela-*` headers were dropped.

Decision (contract precedence, no redesign):

1. The governing contract is the normative spec
   `design-docs/specs/design-server-cli-bots-ask.md` section 3 ("constant-time
   equality on `X-Noko-CSRF` (accepting legacy `X-Riela-CSRF` alias on wire
   interop)"). It is reinforced by the ratified decision D-P11-RIELA-COMPAT in
   `impl-plans/records/p7-decisions.md:408`: artifacts and clients written for Riela
   must keep working. Production code follows this contract and cites it:
   `crates/services/noko-server/src/lib.rs:362` (`admit`, comment
   "D-P11-RIELA-COMPAT"). The checklist line is an audit-status record; for the CSRF
   and profile headers, D-P11-RIELA-COMPAT supersedes it.
2. Removing the alias from `admit` would be a protocol change. The cutover design's
   non-goals forbid that, and it would break D-P11-RIELA-COMPAT. Therefore
   `crates/services/noko-server/src/lib.rs` stays **read-only** and unchanged.
3. Disposition row "Any other repeatable failure: find the root cause and fix it"
   applies. The root cause is a stale test that asserts the superseded clean-break
   behavior. Under "Fix scope", this plan may correct that test in
   `crates/services/noko-server/src/tests.rs` (already in `writePaths`; no manifest
   change). Record the reason in the progress log.

Required test contract (replaces the body of `legacy_riela_headers_are_not_honored`;
rename it to `legacy_riela_headers_are_accepted_as_aliases`, and record the old and
new names in the disposition table). Use the existing helpers in the same file
(`headers()`, `config()`, `admit`); production values come from `config()`
(origin `http://localhost:8787`, CSRF `csrf-test`):

- POST `/graphql` with the correct origin, `application/json` and `x-riela-csrf: csrf-test` (no `x-noko-csrf`) -> `Ok`, and `admitted.browser == true`.
- Same, but `x-riela-csrf: wrong` -> `Err` with code `invalid_csrf`.
- Both `x-noko-csrf: csrf-test` and `x-riela-csrf: csrf-test` -> `Err` with code `invalid_csrf` (no conflicting alias).
- Both `x-noko-profile` and `x-riela-profile` -> `Err` with code `invalid_profile`.
- Duplicate `x-riela-csrf` values -> `Err` with code `invalid_csrf`.
- Each of `x-riela-csrf` and `x-riela-profile` alone on `GET /overview` -> `Ok` with `browser == true`. Keep the existing `x-noko-csrf` and `x-noko-profile` loop unchanged.

Forbidden: editing `lib.rs` or any other production file; editing either design
document; weakening `duplicate_security_headers_rejected` or any other test; deleting
the test instead of correcting it.

Verification for this item, run in both lanes:
`CARGO_BUILD_JOBS=4 CARGO_TERM_QUIET=true mise exec -- cargo nextest run --profile low-mem --locked --offline -p noko-server -E 'test(legacy_riela_headers_are_accepted_as_aliases) | test(duplicate_security_headers_rejected)'`.
For the on lane, add `-p noko-desktop` and wrap the filter in `package(noko-server) & (...)`.
Expected: exit 0 with both tests executed. Then run
`CARGO_BUILD_JOBS=4 CARGO_TERM_QUIET=true mise exec -- cargo clippy --locked --offline -p noko-server --all-targets -- -D warnings`
and expect exit 0.

Owner note (not a task here): the checklist line P6-06 in
`design-docs/specs/design-riela-cleanbreak-audit-checklist.md:99` overstates the header
drop. Report it in the final summary for an owner doc correction.

Resume: after this item, finish the remaining TASK-1 and TASK-3 lanes and the formal
gate (round 1 amendment), with perf_budgets recorded as open.

## Done criteria

- [ ] The progress log has a table: package, test, off-lane log, on-lane log, load average, disposition
- [ ] All TASK-1 tests pass in both lanes, or the remaining cause is recorded
- [ ] Every TASK-2 and TASK-3 test is closed by a rule row or explicitly reported open
- [ ] `formal:test` exits 0, or every failing test has a logged disposition
- [x] `perf_budgets` is recorded as open with its reason
- [x] No load-flake test or timeout was edited

### Redispatch 2026-12-12: fixture repair and design conflict

Log paths below are under `tmp/cutover-10-p10-repair/IMPL-10L/`; each log records host load and exit. All listed passing test runs executed one test.

| Test | Off lane | On lane | Disposition |
|---|---|---|---|
| registered_web_collect_dispatches_authored_synthetic_request | `task2-web-off.log` exit 0 (prior attempt) | `task2-web-on-retry2.log` exit 0 | Both lanes passed; no edit |
| official_web_collect_uses_catalog_authority_and_authenticated_action | `official_web_collect_uses_catalog_authority_and_authenticated_action-off-retry2-1.log` exit 0 | `official_web_collect_uses_catalog_authority_and_authenticated_action-on-retry2-1.log` exit 0 | Both lanes passed; no edit |
| download_dispatch_fetches_native_file_without_notion_credentials | `download-fixed-off.log` exit 0 | `download-fixed-on.log` exit 0 | Deterministic fixture guard defect fixed; initial `download_dispatch_fetches_native_file_without_notion_credentials-off-retry2-{1,2}.log` exit 100 |
| find_child_page_dispatches_paginated_authenticated_requests | `find_child_page_dispatches_paginated_authenticated_requests-off-retry3-1.log` exit 0 | `find_child_page_dispatches_paginated_authenticated_requests-on-retry3-1.log` exit 0 | Passed after fixture repair |
| run_apple_admitted_fake_cli_reaches_container_launch | `run_apple_admitted_fake_cli_reaches_container_launch-off-retry3-1.log` exit 0 | `run_apple_admitted_fake_cli_reaches_container_launch-on-retry3-1.log` exit 0 | Both lanes passed; no edit |
| legacy_riela_headers_are_not_honored | `legacy_riela_headers_are_not_honored-off-retry3-{1,2}.log` exit 100 | Not run | Open: repeatable failure; conflicting design references require reconciliation |
| All remaining TASK-1 and TASK-3 tests | Not run | Not run | Open; stopped at design conflict |
| perf_budgets | Not run | Not run | Open pending `design-docs/user-qa/pending-cutover-performance-evidence.md` |

The Notion test-only destination now uses `Transport::loopback_fixture`; production retains `Transport::new`. Source before SHA-256 `c373dadd8007744578b3900fba0816b73698e013c5c101f7f409e0fb501b4a76`, after `9afa8ed8800e2bc307e58e1db37aca8c8ef413e96c4021f7e17443a820932168`. Clippy `notion-clippy-retry2.log` exited 0.

Blocker: `design-docs/specs/design-server-cli-bots-ask.md:162` accepts legacy CSRF headers, while `design-docs/specs/design-riela-cleanbreak-audit-checklist.md:99` says legacy headers were removed. `crates/services/noko-server/src/lib.rs` currently accepts them, contradicting the unchanged test at `crates/services/noko-server/src/tests.rs:195`. Resolve which contract owns these headers before changing assertions or production behavior; production is outside this plan's write paths. A provisional test change was restored exactly; its logs `legacy-fixed-{off,on}.log` are superseded and do not close the original test.

Formal gate not run. Before any formal build, oracle SHA-256 was `7012f4255ba0ffd88bfc31308098dcf6f38cd402c052e7e2c6092cd74962a492`; `formal/.lake` was not changed by this worker. Remaining work: resolve the blocker, complete the listed isolated lanes, run `NOKO_FORMAL_ORACLE=1 mise run formal:test`, and record the final oracle hash. Serial review, shared documentation and commit remain downstream.

### Redispatch round 2: alias contract and tier1 ownership blocker

The previous legacy-header conflict is resolved by the round 2 amendment. Renamed `legacy_riela_headers_are_not_honored` to `legacy_riela_headers_are_accepted_as_aliases` and implemented all six pinned accept/reject cases without changing production. Both lanes ran two tests successfully; server clippy passed. Prior Notion fixture repair and its passing lanes remain unchanged.

The following logs are under `tmp/cutover-10-p10-repair/IMPL-10L/`. Each isolated run records its exact command and load; each passing test invocation executed its selected test(s).

| Log | Exit | Load averages |
|---|---:|---|
| `round2-actual_stream_limits_enforced-off-1.log` | 0 | 7.72 8.24 8.11 |
| `round2-actual_stream_limits_enforced-on-1.log` | 0 | 8.28 8.29 8.13 |
| `round2-an_unsettled_gate_call_records_its_review_receipt-off-1.log` | 0 | 8.92 9.07 7.59 |
| `round2-an_unsettled_gate_call_records_its_review_receipt-on-1.log` | 0 | 8.56 9.42 7.91 |
| `round2-captured_history_chunks_and_bundle_digest_replay-on-1.log` | 0 | 9.38 8.20 6.99 |
| `round2-ephemeral_host_runs_send_to_completion-off-1.log` | 0 | 5.83 7.75 7.89 |
| `round2-ephemeral_host_runs_send_to_completion-on-1.log` | 0 | 7.15 8.07 8.02 |
| `round2-interop-off.log` | 0 | 3.22 4.10 5.34 |
| `round2-overlapping_regions_charge_one_shared_work_budget-off-1.log` | 0 | 6.96 8.38 8.25 |
| `round2-overlapping_regions_charge_one_shared_work_budget-on-1.log` | 0 | 7.60 8.49 8.29 |
| `round2-oversized_stdout_fails_closed_and_reaps_session-off-1.log` | 0 | 9.90 8.71 8.29 |
| `round2-oversized_stdout_fails_closed_and_reaps_session-on-1.log` | 0 | 11.01 9.10 8.44 |
| `round2-replay_available_vectors-off-1.log` | 0 | 7.08 8.37 8.25 |
| `round2-replay_available_vectors-on-1.log` | 100 | 10.77 8.79 8.40 |
| `round2-replay_available_vectors-on-2.log` | 100 | 9.62 8.61 8.35 |
| `round2-resume_publishes_the_call_of_a_staged_review_gate-off-1.log` | 0 | 8.96 9.58 8.16 |
| `round2-resume_publishes_the_call_of_a_staged_review_gate-on-1.log` | 0 | 7.65 9.52 8.33 |
| `round2-serve_starts_enabled_topic_and_joins_on_cancellation-off-1.log` | 0 | 6.09 8.79 8.20 |
| `round2-serve_starts_enabled_topic_and_joins_on_cancellation-on-1.log` | 0 | 5.52 8.00 7.96 |
| `round2-server-clippy.log` | 0 | 8.93 8.02 6.89 |
| `round2-server-off.log` | 0 | 15.23 7.89 6.68 |
| `round2-server-on.log` | 0 | 10.63 7.94 6.78 |
| `round2-slow_dispatch_does_not_block_heartbeat_or_submission-off-1.log` | 0 | 9.30 8.91 8.40 |
| `round2-slow_dispatch_does_not_block_heartbeat_or_submission-on-1.log` | 0 | 9.51 8.98 8.44 |
| `round2-stalled_artifact_finish_times_out_and_releases_priority_gate-off-1.log` | 0 | 8.46 8.80 8.39 |
| `round2-stalled_artifact_finish_times_out_and_releases_priority_gate-on-1.log` | 0 | 7.45 8.55 8.31 |
| `round2-synthetic_port_reaches_discovery_and_rejects_forgery-off-1.log` | 0 | 10.63 9.02 7.41 |
| `round2-synthetic_port_reaches_discovery_and_rejects_forgery-on-1.log` | 0 | 9.97 9.17 7.54 |

All TASK-1 tests passed in both lanes. All TASK-3 tests except tier1 passed in both lanes and are closed as load flakes. Tier1 passed feature-off but failed feature-on twice: both failures report `Plugins.Web.Collect/boundedSeenNoDates` vector ordering mismatches. It is open as a feature-on JSON-order defect, not a load flake.

**Amendment request:** `crates/tooling/noko-formal-harness/src/adapters/plugins_web/collect.rs`, `bounded_seen_no_dates`, emits `remaining.keys()` in map iteration order. With `serde_json/preserve_order`, this produces insertion order rather than the sorted model result. The adjacent dated-fixture projection has the same pattern and needs inspection. This path is outside IMPL-10L writePaths. Assign the adapter repair and focused reversed-key/truncation regression to an authorized owner, then rerun both tier1 lanes and the required formal gate. Do not modify goldens or weaken vectors.

`NOKO_FORMAL_ORACLE=1 mise run formal:test` was not run because the confirmed out-of-scope tier1 defect blocks the plan. Oracle hash before the gate remains `7012f4255ba0ffd88bfc31308098dcf6f38cd402c052e7e2c6092cd74962a492`; no oracle build was run in this redispatch. `perf_budgets` remains open pending `design-docs/user-qa/pending-cutover-performance-evidence.md`. The stale checklist at `design-docs/specs/design-riela-cleanbreak-audit-checklist.md:99` remains an owner documentation correction.
