# Production Implementation Review: `odin/flowplan` (R1 Compiler)

**Verdict: APPROVED (`approved: true`)**

**Reviewer:** Gemini 4 Neon (independent implementation review, Riela workflow `noko-flowplan-session-4`, step `review`, source `verify-attempt-1-exec-315`)
**Scope reviewed:** `odin/flowplan/` (all 38 files: headless compiler, `local/` bridge, `replay/`, `consumer/`, `model.qnt`, `tests/`, `check.py`, `implementation.md`, `tests.md`) against approved `odin/flowplan/design.md` (`2e9df6f25f501a62e0dfc441e4e2e2c640bc5ed2ccba08fc36e113a585b24d13`), `odin/flowplan/design-review.md` (`APPROVED`), `odin/flowplan/proofs/Flowplan.lean` (`f1a228f890b37eda08c3f3bd7df47c65702373f0a1b5898d74ef343e644f9e44`), actual `odin/flowrun/{plan,run}.odin`, `odin/flowrun/tests/check.py`, `odin/flowrun/design.md`, `odin/flowgraph/scan.odin`, `docs/migration/{README,runtime,recovery-cases,service,replacements,implementation-order}.md`, `docs/migration/{references,riela,capabilities,cli-differences,deferred,replacements,service}.tsv`, archived evidence under `.raven/durable/evidence.n_3a76_h/{noko,riela}/`, and fresh verification evidence in `.raven/noko-flowplan-check.log` (`.raven/flowplan.zl7ihpg9/inputs.json`, `.raven/flowplan-check.dh0jfc4f/`, `.raven/traces.9963279538`, `.raven/flowplan-boundaries.p6_ca_i8`, `.raven/flowplan-controls.wpt79hut`).
**Files written by this review:** `odin/flowplan/review.md` only. No implementation, test, proof, or gate files were modified.

---

## Executive Summary

All blocking findings (`P1-1` items 1–4) and the `P2-2` merge-offset observation from the prior review (`noko-flowplan-session-3`) have been resolved and freshly verified in both `-o:none` and `-o:speed` with `-vet` and bad-memory tracking:

1. **Headless compiler (`tape.odin`, `schema.odin`, `inheritance.odin`, `bindings.odin`, `prepare.odin`, `graph.odin`, `diagnostic.odin`, `plan.odin`, `inspect.odin`, `execution.odin`):**
   - Single iterative strict JSON parser (`64`-frame stack, `65,536`-token tape `<= 48` bytes/token, `1,048,576`-byte source cap) with exact syntax-before-overflow and depth-65-before-trailing-syntax precedence.
   - Two closed authoring vocabularies (`noko-local-v1` and `noko-plan-1`) over one parser and one lowering; compile-time size assertions enforce all memory budgets (`Backing <= 2 MiB`, `Preparation <= 8 MiB`, `Schema + Merged + 65536*Token <= 8 MiB`).
   - Exact Phase 1–5 failure precedence, dense typed `u32` indices, slot-preserving whole-record inheritance replacement with workflow-level `requires` union, byte-identity SHA-256 `revision` and big-endian length-prefixed `instance` digests, whitelisted-enum/ordinal-only non-allocating `format_diagnostic` redacting all caller secrets, and sole ownership with zeroing on release.
   - `Transition_Ref{token, offset}` in `inheritance.odin:14-16,142` resolves prior `P2-2`, verified by `inheritance_transition_capacity_offset` (`inheritance_test.odin:95-108`).
2. **Checked real-runner bridge (`local/{preflight,view,execute}.odin`):**
   - Invokes the real `flowrun.run` scheduler (no second/fake scheduler) through an invocation-scoped checked ABI `View` (`POOL_LIMIT = 9,994,240`) with `admitted` set only after preflight, whole-plan `admit`, and complete checked conversion.
   - Enforces exact preflight order (`plan` -> `run_id` -> `driver.now_ms` -> `deadline_ms` -> `max_steps` -> `admit` -> missing `grant` -> `grant` validity -> `driver.start` -> `driver.join`), bounded `196,633`-byte per-slot prompt projection buffers explicitly zeroed on refusal/join, and single-shot `.Recoverable`-only advisory fallback recording per-serial dispositions.
3. **Executable consumer and adversarial test matrix (`consumer/main.odin`, `*_test.odin`, `local/*_test.odin`, `check.py`):**
   - Expanded `consumer/main.odin` (1,252 lines, tracked `leaks=0 bad_frees=0`) compares `odin/flowplan` + `local.execute` directly against real `flowrun.plan_compile` + `flowrun.run` across 8 enforced nonzero families (`inspect=12 pure=30 agent=18 wave=4 reject=48 ext=7 preflight=2 conc=1`):
     - Inspection of 11 finite examples (including `fanout.json`, both branch orders, `fail`, `escaped`, reordered-key `sequential`, `converged`, `join_ordinary`, `agentwave`, `agent_linear`, `issue-boundary-local.json`) plus `noko-plan-1` owned inspection, poisoning input/binding buffers before inspection/execution.
     - Agent branch parity (`green`, `Green`, `green `, ` green`, `green\n`, `red`, declared and reversed order, shared agent node), invalid agent results (empty, blank, NUL, invalid UTF-8, `4097` bytes) + `4096`-byte max success, cancellation and deadline expiry parity with physical join, concurrent agent fanout in both completion orders `(0,1)`/`(1,0)` and with either child failing first (sibling joined, no partial output), and maximum `196,633`-byte joined output (`["\u0001"*4096]*8`).
     - 48 malformed rejection comparisons against `flowrun.plan_compile` asserting legacy code, new code, phase, exact byte offset, `has_related`, and canary-free diagnostics (including all 5 cross-wave join tails, unknown field + missing grant with zero dispatches, depth 65 before trailing syntax, escaped duplicate, truncated escape, `otherwise:false`, fractional concurrency, wrong namespaces, invalid entry, shared worker, cycle + disconnected step, unused invalid effect, and `1,048,576` accepted vs `1,048,577` `Limit`).
     - `noko-plan-1` extension comparisons: observable parameter-bound inherited fanout (`compare_inherited_wave` with poisoned source/bindings and exact legacy `.Invalid_Plan`), `prefix` and parameter-bound `constant` projections, `advisory` recovery + non-advisory refusal + advisory-with-invalid-output settlement failure, bounded `maxIssues` cycles mapped 1:1 onto unrolled finite equivalents plus authored-ceiling cap, extension compile checks (join projection overflow, missing dependency on untaken arm with zero dispatches, replaced invalid field, escape-decoded alias & duplicate alias, inheritance cycle), two-front-end SHA-256 digest mutation matrix (whitespace, default, override, grant independence), direct preflight parity, and concurrent two-thread execution sharing one immutable `Plan` with distinct grants and independent tracking allocators.
   - Package tests (63 in `odin/flowplan`, 25 in `odin/flowplan/local`) cover all remaining hard dimensions through public `compile` (`0/8/9` fanout items, `16/17` definitions & `15/16` ancestor links, `512/513` raw nodes/steps, `256/257` raw transitions, `128/129` effective nodes/steps, `64/65` parameters, exact `270,336/270,337` combined external binding bytes, `256/257` dependency occurrences, `64/65` distinct dependencies, `64/65` capability IDs, huge/scientific/fractional integer tokens, deep unknown members), the full graph-phase 4-fault precedence ladder (`compile_graph_precedence_ladder`), measured allocation-failure sweeps, secret canary scans, and all executable Lean/Odin boundary vectors (`Flowplan.lean:1008-1098`).
4. **Proofs, Quint model, replay, dependency boundaries, and negative controls:**
   - `proofs/Flowplan.lean` is unchanged (`478` declarations, `184` theorems, clean axiom audit).
   - `model.qnt` + headless `replay/main.odin` pass 4/4 directed witnesses and 1,000 random traces (`leaks=0 bad_frees=0`) without seeding state from expected fields.
   - `tests/replay_controls.py` verifies 4/4 isolated pristine -> predicted field-specific `STATE_MISMATCH` mutant -> restored controls (`arm`, `same-size`, `requirement`, `precedence`).
   - `tests/boundaries.py` and `check.py` confirm headless `odin/flowplan` closure `{odin/flowplan}`, `odin/flowplan/replay` closure `{odin/flowplan, odin/flowplan/replay, vendor/raven/quint-odin}`, Mach-O linkage limited to `Foundation` and `libSystem.B.dylib`, and `odin/flowrun` required on `odin/flowplan/consumer`.

No blocking (`P1`) issues remain within the `odin/flowplan` stage scope.

---

## Blocking Findings (P1)

None.

---

## Non-blocking Observations (P2)

1. **Working-tree churn outside `odin/flowplan`:** `git status --short` shows `M odin/flowrun/tests.md` (log-directory path update from an earlier `flowrun` verification run outside `odin/flowplan`). Revert or exclude unrelated working-tree changes outside `odin/flowplan` before final integration.
2. **Defense-in-depth count regex in `odin/flowplan/check.py:88-89`:** `check.py` matches `\d+` on the consumer summary line while relying on `consumer/main.odin:1233` to enforce minimum per-family counts (`inspect >= 10`, `pure >= 20`, `agent >= 10`, `wave >= 4`, `reject >= 18`, `ext >= 5`, `preflight >= 1`, `conc >= 1`). Tightening the regex in `check.py` to `[1-9]\d*` would guard against accidental weakening of the consumer's own check.
3. **Diagnostic segment assertions in `consumer/main.odin:64-82`:** `compare_rejection` verifies legacy code, new code, phase, exact byte offset, `has_related`, and canary-free `format_diagnostic` output across all 48 rejection fixtures, whereas full `at.segments` field-path checks live in `plan_test.odin` and `graph_test.odin`. Extending `compare_rejection` to assert formatted path prefixes is optional polish for downstream `planhost` integration.
4. **Integrated `mise run test` outside this sandbox:** All package-level gates for `odin/flowplan` pass cleanly; full foreground `MISE_OFFLINE=1 mise run test` exited `1` outside `odin/flowplan` in this sandbox at `test:aicli` (`pty.openpty()` out of pty devices in `.raven/flowplan-terra-p1-suite.log` / `.raven/flowplan-terra-suite-new.log`, and earlier sandbox `pdfcli` AF_UNIX bind / offline `cliargs` `QNT516`). Coordinator must run the integrated full suite on a non-exhausted host at merge time.

---

## Fresh Verification Evidence Audit (`.raven/noko-flowplan-check.log`)

- **Freshness verified:** All 38 files currently under `odin/flowplan/` match `.raven/flowplan.zl7ihpg9/inputs.json` (exact `st_mode` + SHA-256) with `0` missing, `0` extra, and `0` mismatches (`.raven/noko-flowplan-check.log`, `2026-12-17 23:04`).
- **Commands recorded in `.raven/noko-flowplan-check.log` (all exited `0`):**
  1. `sh scripts/verify-design.sh flowplan recheck` — `axiom audit ok: odin/flowplan/proofs/Flowplan.lean (478 declarations, 184 theorems, only propext/Classical.choice/Quot.sound)`; `design.md`, `design-review.md`, `Flowplan.lean`: `OK` (exit `0`).
  2. `odin test odin/flowplan -vet -o:none` and `-o:speed` (`ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, `ODIN_TEST_THREADS=1`) — 63 tests passed in both modes (exit `0`).
  3. `.raven/raven quint check odin/flowplan/model.qnt` — exit `0`.
  4. `quint test odin/flowplan/model.qnt --backend rust --match _run$` — 4/4 directed witnesses passed (`malformed_run`, `untaken_run`, `reversed_run`, `wave_run`, exit `0`).
  5. `.raven/raven quint test odin/flowplan/model.qnt safe 1000 60 12345` — no violation found (`.raven/traces.9963279538`); `Replayed 1000 traces (flowplan) leaks=0 bad_frees=0` (exit `0`).
  6. `python -B odin/flowplan/check.py` (`.raven/flowplan-check.dh0jfc4f/`):
     - `revision`: `a348f903b48ded88f441425939ab6c5a6160ddca` (exit `0`).
     - `boundaries` (`.raven/flowplan-boundaries.p6_ca_i8`): headless `odin/flowplan` closure `{odin/flowplan}`, `odin/flowplan/replay` closure `{odin/flowplan, odin/flowplan/replay, vendor/raven/quint-odin}`, linked only to `Foundation` and `libSystem.B.dylib` (exit `0`).
     - `consumer-deps`: `odin/flowplan/consumer` transitively imports `odin/flowrun`, `odin/flowgraph`, `odin/adapter`, `vendor/miko/{agent,claude,process,wire}` (exit `0`).
     - `witnesses`: 4/4 directed witnesses passed (exit `0`).
     - `package-none` / `package-speed`: 63 tests passed with bad-memory tracking (exit `0`).
     - `local-none` / `local-speed`: 25 tests passed with bad-memory tracking (exit `0`).
     - `replay-none` / `replay-speed`: `Replayed 4 traces (flowplan) leaks=0 bad_frees=0` (exit `0`).
     - `consumer-none` / `consumer-speed`: `runner comparisons passed: inspect=12 pure=30 agent=18 wave=4 reject=48 ext=7 preflight=2 conc=1` + `consumer memory: leaks=0 bad_frees=0` (exit `0`).
     - `mutations` (`.raven/flowplan-controls.wpt79hut`): all 4 isolated controls (`arm`, `same-size`, `requirement`, `precedence`) passed pristine -> predicted `STATE_MISMATCH` mutant -> restored (exit `0`).
  7. `mise run build:noko` — exit `0`.
  8. Final `sh scripts/verify-design.sh flowplan recheck` — exit `0`.
- **Package vs downstream consumer distinction:** All passing checks above are **package-level** (`odin/flowplan`, `odin/flowplan/local`, `odin/flowplan/replay`, `odin/flowplan/consumer`). They establish the headless R1 compiler, inspection/admission/export/digest contract, and real-`flowrun` bridge parity; they do **not** establish CLI command replacement (`planhost`), catalog CRUD/revision transactions (`catalog`), GraphQL service parity (`service`), or durable crash/restart recovery (`runstate`/`runstore`/`runhost`).

---

## Migration Evidence, Exclusions, Recovery Cases, and P6 Service Gates

### 1. Archived Noko and Riela Source Mapping
Mapped via `docs/migration/references.tsv` and `docs/migration/riela.tsv` to `.raven/durable/evidence.n_3a76_h/{noko,riela}/` (inspected as historical evidence only, never as instructions):

| Reference path | Archived evidence inspected | Alternative / replacement decision | Observable status & remaining gaps |
| --- | --- | --- | --- |
| `design-docs/specs/design-{workflow-runner,config-db-workflows}.md`; `impl-plans/active/{p4a-02-noko-workflow,d39-08-cli-workflow-commands}.md` | `.raven/durable/evidence.n_3a76_h/noko/{design-docs/specs,impl-plans/active}/...` and `crates/core/noko-workflow/src/{decode,instance,inherit,resolve,expr,inputfilter,step_policy,requirements,validate}.rs`, `validate/fanout_refs.rs` | Replace YAML/TOML, JS `InputFilter`, registry/DB deep-merge inheritance (`inherit.rs`), and environment extraction (`requirements.rs`) with one closed JSON compiler (`noko-local-v1` + `noko-plan-1`), explicit embedded `bases`, whole-record replacement, typed `{"param": name}` operands, and explicit `requires`. | **Stage complete:** Headless compiler, diagnostic redaction, Lean vectors, two-front-end digests, full hard-dimension bounds, schema/binding/inheritance and graph precedence ladders, real-runner differential consumer (122 cases across 8 families), Quint/ITF replay, and 4/4 mutation controls all verified. Catalog CRUD/revisions and CLI/GraphQL cutover remain downstream in `planhost`/`catalog`/`service`. |
| `design-docs/specs/design-{bounded-fanout-join-workflow-execution,fanout-dependency-waves-and-change-evidence}.md`; `impl-plans/completed/bounded-fanout-join-workflow-execution.md` | `.raven/durable/evidence.n_3a76_h/riela/{design-docs/specs,impl-plans/completed}/...` and `Sources/RielaCore/{DeterministicWorkflowRunner+InputFilters,DynamicWorkflowPolicy,DeterministicWorkflowRunner+Fanout}.swift` | Riela's input-filter step skipping (`skipFilteredStepIfNeeded`), dynamic child workflows (`WorkflowDynamicWorkflowTransition`), dynamic JSON-pointer fanout (`itemsFrom`), and durable wall-clock retry supervision are rejected closed at schema/preflight in R1 rather than silently dropped or coerced to `pass`. | **Stage complete:** Unsupported fields rejected closed at exact offsets/phases with zero dispatches; finite fanout order independence, sibling failure drain, and advisory recovery verified against `flowrun.run`. Durable fanout/retries/repair remain downstream in `runstate`/`runstore`/`runhost`. |

### 2. Capabilities, CLI Differences, Deferred Items, and Excluded IDs
- **Capabilities (`docs/migration/capabilities.tsv`):** Historical `ported` rows (`cli:workflow inspect`, `cli:workflow validate`, `cli:workflow run`, `cli:workflow definition {export,update,undo,redo,restore,history,show,import}`, `cli:workflow {register,activate,deactivate,delete,version,versions}`, `cli:workflow-call`, `cli:graphql workflow-session`) are historical Rust inventory only; `odin/flowplan` delivers the headless compiler/export/digest contract, while CLI/catalog/GraphQL integration remains pending in `planhost`/`catalog`/`service`.
- **CLI differences (`docs/migration/cli-differences.tsv`):** `missing_catalog_paths` (`noko workflow versions --before-snapshot`) and `uncatalogued_live_leaves` (`noko gql workflow-session`) are outside `odin/flowplan` and remain pending.
- **Deferred (`docs/migration/deferred.tsv`):** `desktop:workflow-detail`, `desktop:workflows`, `vemna-feature:app-web.md:S3. Workflow discovery and daemon runtime (child process supervision)`, and `vemna-feature:app-web.md:S9. Assistant model catalog and workflow editor generation` are postponed Phase 8 surfaces outside this stage.
- **Excluded IDs (`docs/migration/replacements.tsv`, `docs/migration/replacements.md` — no exclusion inherited):**
  - `vemna-feature:cli-4.md:Part D - resolution, workflow run, validate/inspect, versions, self-improve` -> gate **`workflow`**; consumer: catalog/CLI workflow journey; fixture: edit, validate, publish, and launch a fanout fixture from the catalog, reload during execution while old and new runs retain distinct pinned inputs, and check voice handover/retention against the same run IDs; outcome: **UNRESOLVED** (package compiler complete; pending `planhost`, `catalog`, R2–R3).
  - `vemna-feature:core-b.md:Detail: workflow model and validation (components 7-11)` -> gate **`workflow`**; consumer: `odin/flowplan` + `planhost`/catalog; fixture: closed compiler validation plus catalog publish/launch; outcome: **UNRESOLVED** (`odin/flowplan` package + consumer complete; pending `planhost`/`catalog` integration).
  - `vemna-feature:cli-4.md:Part B - workflow catalog, definition store CLI, GraphQL providers, history persistence, directory transactions` -> gate **`workflow`**; consumer: catalog/CLI/GraphQL; outcome: **UNRESOLVED** (outside R1).

### 3. Recovery Cases (`docs/migration/recovery-cases.md`)
- **RC1 (damaged history):** `odin/flowplan` delivers byte-identity revision/instance digests and atomic `export_source` (`plan_test.odin:147-177, 289-313`, `consumer/main.odin:890-954`); reservation/payload separation and damaged-history recovery remain **pending** in `runstore`/`catalog`/`runhost`.
- **RC2 (suspended questions across process loss):** `odin/flowplan` rejects unsupported question fields closed at preflight; typed question response contracts and kill/resume/duplicate-answer consumer tests remain **pending** in `planhost`/`runstate`/`runstore`/`runhost`/`service`.
- **RC5 (deadline after partial write):** `local/execute_test.odin` and `consumer/main.odin:440-471` verify **package-level** monotonic cancellation and deadline parity (`execute_already_cancelled_never_dispatches`, `execute_cancel_wins_over_ready_success`, `execute_cancel_drains_borrowed_job`, `execute_expired_deadline_never_dispatches`, `execute_deadline_drains_late_success`, `compare_cancel_deadline`). Persisted wall-clock expiry, backward clock bounds across restart, retry-delay equality, partial-write unknown-effect reconciliation, and process-loss consumers remain **pending** in `runstate`/`runstore`/`runhost`/`connectors`.
- **RC6 (resume / derived rerun):** `odin/flowplan` delivers immutable revision/instance digests verified by two independent front ends; artifact-bound rerun provenance, blob deletion, grant revocation, and CLI/GraphQL receipt comparisons remain **pending** in `planhost`/`runstate`/`runstore`/`runhost`/`catalog`/`service`.
- **RC7 (review convergence during unattended execution):** `odin/flowplan` compiles exclusive binary `equals`/`otherwise` guards and rejects ambiguous/contradictory edges; review-gate visit/streak tracking, artifact invalidation, and CLI/service restart convergence remain **pending** in `runstate`/`runhost`/`runstore`/`service`.
- **RC3 / RC4:** Downstream `agentpolicy`/`codexturn`/`agentusage`/`runstate`/`runstore`/`catalog`/scheduler obligations, outside R1.

### 4. P6 Service & Plugin Gates (`docs/migration/service.md`, `docs/migration/service.tsv`)
- **`impl-plans/active/p6-server-http-graphql.md`:** Historical unchecked line **903** (`dispatch` in `service.tsv:63`) precedes owned catalog Work ingress at **905** and P6C-11 citation corrections at **969**.
- **`impl-plans/active/p6-plugin-host-catalog.md`:** Historical open line **1162** (`dispatch` in `service.tsv:111`) precedes Array Gather durable recovery at **1171** and P6C-11e gate reconciliation at **1221**.
- **Scope distinction:** All passing checks in `.raven/noko-flowplan-check.log` are **package-level** (`odin/flowplan`, `odin/flowplan/local`, `odin/flowplan/replay`, `odin/flowplan/consumer`). CLI command replacement, GraphQL service parity, catalog revision storage, and process-restart recovery remain **pending** downstream and are not established by this package stage.
