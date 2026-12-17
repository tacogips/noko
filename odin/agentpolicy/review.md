APPROVED

# Implementation and Verification Review: `odin/agentpolicy` (R4)

**Verdict: APPROVED (`when.approved = true`), scoped to `odin/agentpolicy` (R4)**

Independent Neon review of `odin/agentpolicy` at commit `85b5454` in Riela session `noko-agentpolicy-session-4` against:
- approved `odin/agentpolicy/design.md` (`c39ae77832800a195d0d693e4512c6266b24732c90938e59b6f516b928efc2b5`),
- `odin/agentpolicy/design-review.md` (`b747a5aa69d8c369e754c2ff8f042ecb9361ba4e1737aa69c2bbf533168b4780`),
- `odin/agentpolicy/proofs/Agentpolicy.lean` (`b370e31b85c3660fd7d39f2392fe79c27e5572c547f25456349b72b5555010cb`),
- `odin/flowrun/design.md`, `AGENTS.md`, `.agents/skills/odin-package-design/SKILL.md`,
- `docs/migration/{README,runtime,recovery-cases,service,replacements,implementation-order}.md`,
- migration TSV ledgers (`references.tsv`, `riela.tsv`, `capabilities.tsv`, `cli-differences.tsv`, `deferred.tsv`, `replacements.tsv`, `service.tsv`),
- durable evidence trees under `.raven/durable/evidence.6pu_ekhj/{noko,riela}/`,
- pinned `vendor/miko/{agent,claude,codex,process,wire}` (`ab35054`), and
- fresh `.raven/noko-agentpolicy-check.log`, `.raven/agentpolicy.5utj7s44/inputs.json`, `.raven/agentpolicy-check/control.dqf338te/`, and `.raven/traces.1645895830/`.

Only `odin/agentpolicy/review.md` was written during this review. No implementation, test, proof, vendor, or gate files were edited.

---

## Summary

All five findings (`F1`–`F5`) from the prior rejection are resolved in commit `85b5454` and independently confirmed by fresh command-gate evidence (`.raven/noko-agentpolicy-check.log`, generated after all source edits and matching `.raven/agentpolicy.5utj7s44/inputs.json`).

The package cleanly separates the 14-vendor capability catalog, pure fail-closed authority intersection (`admission.odin`), single-use grants (`grant.odin`), monotonic deadline/control sampling (`clock.odin`, `control.odin`), single-writer lifecycle and 10-row settlement precedence (`lifecycle.odin`), zero-IO usage normalization and subscription assessment (`usage.odin`, `assessment.odin`), and the synchronous Darwin single-turn worker (`worker/execute.odin`, `worker/result.odin`) using pinned `vendor/miko` without duplicating Miko or touching out-of-scope packages (`odin/adapter`, `odin/cmd`, `odin/flowrun`, `vendor/`).

No blocking defects or regressions were found. Three minor non-blocking follow-up observations (`N1`–`N3`) are recorded below for optional future hardening.

---

## Closure of Prior Findings (F1–F5)

1. **F1 (Closed — `check.py` dependency gate, production-mutant restore, regressions, and full-schema enforcement):**
   - `odin/agentpolicy/check.py:78-102` passes explicit `--require` and `--forbid` (`odin/cmd`, `odin/flowrun`, `odin/adapter`, `vendor/odin-http-client`, `vendor/odin-graphql`) flags to `.agents/skills/odin-package-design/scripts/deps.py` and asserts exact stdout directory closure equality (`got == want`) for `odin/agentpolicy`, `odin/agentpolicy/replay`, and `odin/agentpolicy/worker` (verified in `control.dqf338te/deps-{agentpolicy,replay,worker}.log`).
   - `check.py:296-332` explicitly pairs each scratch-copy production mutant (`prod-charged`, `prod-published`, `prod-oom`) with its own trace (`charged`, `final-stop-published`, `oom-verdict`), verifies pristine build+replay exit `0`, mutant build exit `0` + mutant replay exit `1` at the exact predicted `step`/`action`/`field`/`expected`/`actual`, and restore build exit `0` + restored replay exit `0` on that **same** trace (verified in `control.dqf338te/prod-*-{pristine,mutant,restored}.log`).
   - `check.py:245-247, 273-278` executes all 6 checked-in `odin/agentpolicy/replay/tests/*.itf.json` regressions and all 42 `odin/agentpolicy/tests/settlement_controls.py` observation controls.
   - `LEGACY_FIELDS` / `EVENT_FIELDS` partial-schema fallbacks are removed from `replay/main.odin` and `check.py`, and `check.py:252-271` verifies that missing-field (`Missing_Field: verdict`), extra-field (`Unexpected_Field: bogus`), and unknown-op (`unknown operation`) traces fail at `kind DECODE`.

2. **F2 (Closed — full lifecycle `model.qnt` and `replay/main.odin`):**
   - `odin/agentpolicy/model.qnt:1-126` starts in `phase: "Idle", grant_state: "Fresh"`, models `begin` (`Fresh -> Held`), `dispatch`, `stop`, `event`, `permission`, `invalid_event`, `sink_closed`, and all 14 `finish*` variants (`finish`, `finish_stopped`, `finish_usage`, `finish_unknown`, `finish_invalid_usage`, `finish_cleanup`, `finish_refusal`, `finish_truncated`, `finish_unverified`, `finish_tool`, `finish_oom`, `finish_primary`, `finish_contract0`, `finish_contract2`) across two owners (`1`, `2`), two serials (`42`, `43`), and tiny caps (`maxEvents = 2`, `maxBytes = 3`, `nbytes` in `{0, 1, 2}`).
   - Independent history witnesses (`dispatches <= 1`, `finishes <= 1`, `stutter_ok`) are checked in `safe` (`model.qnt:96`), 28 directed `_run$` tests pass (`control.dqf338te/quint-directed.log`), and 1000 seeded traces replay cleanly with `leaks=0 bad_frees=0` (`control.dqf338te/quint-seeded.log`). Independent inspection of `.raven/traces.1645895830` confirmed all 22 ops (~2792–2935 steps each), all 5 phases, and all 13 verdicts are exercised.
   - `odin/agentpolicy/replay/main.odin:200-217` compares all 16 observables (`phase`, `grant_state`, `charged`, `published`, `spent`, `cause`, `verdict`, `cleanup_failed`, `accepted`, `usage`, `unresolved`, `events`, `bytes`, `dispatches`, `finishes`, `stutter_ok`) on every step, backed by 18 pristine/mutant/restored trace controls in `check.py:198-241`.

3. **F3 (Closed — offline worker/integration fixture coverage):**
   - Independent `launches` markers in `worker/integration/fixture/codex.py:34-38` and `worker/integration/fixture/wrapper/main.odin:42` prove `0` fixture launches across denied calls (`codex_denied_calls_do_not_launch`, `claude_wrapper_denial_does_not_launch_and_model_launches_once`) and `1` launch on admitted turns (`codex_admitted_turn_launches_once_and_reports_exact_usage`).
   - `worker/integration/fixture_test.odin` exercises Codex prompt escaping, fragmented lines, interleaved `ThinkingDelta`/`TextDelta`/`ResponseSnapshot` ordering, foreign IDs, early usage, missing vs measured-zero usage, ACK+EOF, tool request (`commandExecution`), abnormal exit, late duplicate terminal frames, event/stream bounds at `cap` and `cap + 1`, and blocked-write withdrawal (`Revoked` and `Cancelled`, synchronized on `blocked-ready`), plus 13 Claude vendor scenarios (`chunky` with normalized usage assertions, `crlf`, `error_result`, `bad_json`, `partial_exit`, `exit7`, `kill_self`, `deny_tool`, `control_request`, `usage_zero` -> `Unverified`, `empty`, `blank_fallback`, `dup_result`), `ignore_term`, and `group_holder` with bounded teardown, PID/PGID death checks, and `/dev/fd` baseline restoration.
   - `worker/execute_test.odin` covers startup withdrawal (`worker_startup_withdrawal_prevents_dispatch`), post-return revocation (`worker_post_return_revocation_blocks_commit`), progress-sink reentry (`worker_progress_reentry_cannot_reuse_reserved_grant`), and synthetic sentinel non-disclosure (`worker_sentinel_not_disclosed_on_failure`).

4. **F4 (Closed — `Grant_State.Invalid` classification and integer `now_ms`):**
   - `worker/execute.odin:141` checks `grant == nil || control == nil || grant.state == .Invalid` and returns `.Missing_Authority` before checking `.Duplicate`, covered by `worker_missing_or_unissued_authority` (`worker/execute_test.odin:846-864`).
   - `worker/execute.odin:60-68` replaces floating-point duration conversion with integer nanoseconds (`time.duration_nanoseconds(time.tick_since(r.origin))`), mapping negative deltas to `max(u64)` expiry.

5. **F5 (Closed — exhaustive vendor/authority and usage-source/tag unit matrices):**
   - `admission_test.odin:248-363` tests all 14 canonical vendors × operations/outputs, single-field flips of every authority trust flag, revision, ID, and ceiling (`Policy`, `Launcher`, `Workspace`), `features != 0`, `tools = .ShellReadonly`, Claude `.Approved` and non-empty `codex_home` rejection, and blank prompts.
   - `assessment_test.odin:294-348` tests all 6 eligible usage providers across all 5 source families, unsupported vendor/source pairs, invalid enum ordinals (`Vendor(99)`, `Source(99)`, `Credit_Unit(99)`, `Window_Kind(99)`, `Subscription_Status(99)`), unknown `Credit_Field` bits (`1 << 4`), `duration_s == 0`, and `.Billing_Cycle` windows.

---

## Non-Blocking Observations (Optional Follow-Up)

- **N1 (`odin/agentpolicy/replay/main.odin:108-109`):** `case "begin"` pre-filters `if ticket == s.ticket` before calling `policy.controlled_begin(&s.grant, &s.run, &s.control, s.route, 42)` instead of passing a route with `act.owner` and `u64(act.serial)` directly into `policy.controlled_begin`. All other replay ops (`dispatch`, `stop`, `event`, `permission`, `sink_closed`, `invalid_event`, and all `finish*` variants) pass `ticket` directly to the production transitions, and `controlled_begin`'s own stale-owner/stale-serial/39-substitution fences are already verified in `grant_test.odin` and `transitiontest/transition_test.odin`. Removing the `if ticket == s.ticket` pre-filter in a later pass would exercise `controlled_begin`'s own rejection paths directly during replay as well.
- **N2 (`odin/agentpolicy/worker/integration/fixture_test.odin:1775-1795`):** `claude_ignore_term_teardown_reaps_group` verifies bounded teardown, PID/PGID death, `/dev/fd` baseline, and non-publication, but checks `callbacks_at_return >= 0` (trivially true) rather than `rec.count > 0` and does not assert `out.receipt.lifecycle.cause == .Timeout` / `verdict == .Stopped`.
- **N3 (`odin/agentpolicy/worker/execute_test.odin:946-962`):** `worker_post_return_revocation_blocks_commit` proves post-return revocation overrides `.Process` at line 210 via `execute_with_clock`; the post-validation commit fence at line 221 after a valid `end_turn` answer is covered by pure `grant_finish`/`final_stop` tests, Quint (`final_stop_run`), and Lean.

---

## Fresh Verification Evidence Audited

| Check | Command / Source | Result & Complete Log Path |
|---|---|---|
| Input snapshot | `.raven/agentpolicy.5utj7s44/inputs.json` | Exact SHA-256 hashes bound to commit `85b5454`; all source timestamps precede `.raven/noko-agentpolicy-check.log` |
| Design/proof recheck (pre & post) | `sh scripts/verify-design.sh agentpolicy recheck` | Exit `0`: `axiom audit ok: odin/agentpolicy/proofs/Agentpolicy.lean (1743 declarations, 737 theorems, only propext/Classical.choice/Quot.sound)` (`.raven/noko-agentpolicy-check.log:2-7, 180-185`) |
| Lean/Odin differentials (`-o:none`, `-o:speed`) | `tests/{assessment,clock,clock_sequence,stream_bounds,event_bounds}` | Exit `0`: `1080` assessments + `160` settlements, `1372` clock decisions, `16807` 3-sample sequences, `343` stream bounds, `49` event bounds matched in both modes (`control.dqf338te/{assessment,clock,clock-sequence,stream-bounds,event-bounds}.log`) |
| Dependency boundary checks | `deps.py` with explicit `--require`/`--forbid` + exact stdout closure check | Exit `0` for `odin/agentpolicy`, `replay`, and `worker` (`control.dqf338te/deps-{agentpolicy,replay,worker}.log`) |
| Native suites (`-o:none`, `-o:speed`, `-vet`, bad-memory tracking) | `odin test` on `agentpolicy` (`71`), `worker` (`50`), `worker/integration` (`49`), `transitiontest` (`7`) | Exit `0`: all `177` tests passed in both modes (`354` total test runs, zero leaks/bad frees) (`control.dqf338te/{package,worker,integration,transition}-{none,speed}.log`) |
| Quint check, directed & 1000-trace replay | `.raven/raven quint check`, `quint test --backend rust --match _run$`, `.raven/raven quint test ... safe 1000 60 12345` | Exit `0`: `28` directed runs passed; `1000` traces replayed (`leaks=0 bad_frees=0`, `.raven/traces.1645895830`) (`control.dqf338te/quint-{check,directed,seeded}.log`) |
| Trace, regression, malformed, settlement & production-mutant controls | `python -B odin/agentpolicy/check.py` | Exit `0`: `18` trace pristine/mutant/restored controls (all exact `STATE_MISMATCH`), `6` checked-in regressions, `3` malformed `DECODE` rejections, `42` settlement controls, and `3` scratch-copy production mutants (`prod-charged`, `prod-published`, `prod-oom`) all passed (`control.dqf338te/*`) |
| Linked `noko` build | `mise run build:noko` | Exit `0` (`.raven/noko-agentpolicy-check.log:177-179`) |
| Submodule pins & scope | `git submodule status`, `git diff --stat 3d660b6..HEAD` | Pinned `vendor/miko` `ab35054`, `vendor/raven` `bebee8a`, `vendor/odin-graphql` `0eb0e4f`, `vendor/odin-http-client` `28b13d6`; all code edits strictly scoped to `odin/agentpolicy/` |

Repository-wide `mise run test` remains outside this offline stage because its listener tests conflict with the no-network boundary; coordinator owns integrated full-suite verification.

---

## Migration Evidence, Ledger Cross-Checks, Recovery Cases, and P6 Gates

### Source path mapping (`references.tsv` and `riela.tsv`)

| Index / Historical path | Durable evidence path inspected | Decision, alternatives & remaining gap |
|---|---|---|
| `references.tsv`: `design-docs/specs/{design-aiagents-acp,design-muse-acp-and-unified-usage}.md`, `impl-plans/active/{p6-acp-agents-typed-providers,muse-03..07}.md` | `.raven/durable/evidence.6pu_ekhj/noko/crates/ai-agents/noko-ai-agents/src/{core/vendor.rs,utilities/usage/mod.rs}` and `crates/services/noko-adapter/src/agent_routes.rs` | Exact 14-vendor `Vendor` catalog (`vendor/miko/agent/catalog.odin`) and 6 subscription usage providers (`ClaudeCode`, `Codex`, `KiroAcp`, `MuseAcp`, `Antigravity`, `Gemini`) match Rust `core/vendor.rs` and `utilities/usage/mod.rs`. Cursor/CursorAcp/CursorApi, Claude/Anthropic, Gemini/Antigravity, and OpenAI/OpenRouter stay distinct with no silent fallback; `Decision_Provider` stays independent without JSON downgrade. Only `claude-code` (`Text`) and `codex` (`Text`, `Approved`) execute; the other 12 transports reject before launch. Rejected alternatives: parallel Miko copy or modifying `odin/adapter`. Remaining gap outside this stage: the 12 blocked transports, `Decision`, `Subscription_Fetch`, and CLI/service wiring remain open downstream. |
| `riela.tsv`: `design-docs/specs/{design-open-model-provider-routing,design-agent-prompt-overflow-guard}.md`, `impl-plans/completed/prompt-overflow-guard-04-failure-kind-consumers.md:94-111` | `.raven/durable/evidence.6pu_ekhj/riela/Sources/RielaAdapters/{AgentGatewayNodeAdapter.swift,AgentGatewayACPV2Turn.swift,GatewayTurnLifetime.swift}` | Vendor identity separated from transport selection (`gatewayVendor`), fail-closed unknown field/bit rejection, explicit `end_turn` terminal evidence (`AgentGatewayACPV2Turn.swift`), and synchronous drain-through-shutdown (`GatewayTurnLifetime.swift`) delegated to pinned `vendor/miko` + `worker.execute`. Verified offline with slow `ignore_term` and `group_holder` teardown fixtures. Remaining gap outside this stage: durable host fencing and cross-restart reconciliation. |

### Ledger cross-checks (`capabilities.tsv`, `cli-differences.tsv`, `deferred.tsv`, `replacements.tsv`, `replacements.md`)

- **`capabilities.tsv` (`agents` route, 100 rows):** Remains open overall; this stage completes only the headless R4 policy/worker boundary for `claude-code` (`Text`) and `codex` (`Text`, `Approved`).
- **`cli-differences.tsv`:** `noko provider save` (`agents`) and `noko model show` (`triage`) remain pending downstream catalog/CLI surfaces.
- **`replacements.tsv`, `replacements.md`, and `deferred.tsv` (24 exact excluded IDs in `design.md:523-548`):** No historical exclusion is inherited. Every one of the 24 IDs remains **unresolved/open** pending its full end-to-end consumer gate:
  - `provider` gate (`vemna-feature:agent-gateway.md:15. Tests (\`Tests\`)`, `vemna-feature:agent-gateway.md:16. Conformance tooling (\`scripts\`)`, `vemna-feature:delta-53f3a229.md:2.4 Model and provider catalog (Models view)`, `vemna-feature:delta-53f3a229.md:3.4 RielaCLI and RielaServer: model/provider catalog, pairing, remotes (14 + 5 files)`, `vemna-feature:delta-53f3a229.md:Models view`, `vemna-feature:gateways-c.md:1. Package manifest`, `vemna-feature:gateways-c.md:Credential environment variables (names only)`, `vemna-feature:gateways-c.md:Package manifest`, `vemna-feature:gateways-c.md:Platform notes`): package-level scripted Claude/Codex turns, cancellation, one-charge, and Lean/Odin differential fixtures now pass, while downstream model/cost discovery through Miko and CLI/view consumers remain unresolved/open.
  - `bundle`, `control`, `evidence`, `remote`, `service`, `topic`, `turn` gates (all remaining 15 exact IDs in `design.md:525-548`): outside this headless package and unresolved/open downstream.

### Recovery cases (`docs/migration/recovery-cases.md`, RC1–RC7)

- **`RC3` (Prompt overflow during stall recovery — directly applicable):** *Current package checks:* pre-launch `65536`-byte prompt cap with zero charge (`worker_oversized_prompt_does_not_reserve`), zero-launch fixture marker proofs on denial (`codex_denied_calls_do_not_launch`), synthetic sentinel non-disclosure (`worker_sentinel_not_disclosed_on_failure`), distinct local rejection vs `Timeout` vs driver failure vs `result_out_of_memory`, conservative `unresolved` flag, and at-most-once usage normalization. *Pending downstream consumer tests:* `codexturn` redacted handover assembly and provider-rejection launch accounting, `runstate`/`runhost` heartbeat-only/fenced-attempt/explicit-retry tests, and `agentusage` duplicate/reverse-order replay.
- **`RC5` (Deadline after a partial write — single-attempt boundary):** *Current package checks:* single monotonic deadline without renewal, integer `now_ms` and backward-clock expiry (`tests/clock/`, `tests/clock_sequence/`), `retry.max_attempts = 1`, post-return/blocked-write withdrawal, and conservative `unresolved` marking without automatic retry or fallback. *Pending downstream consumer tests:* cross-restart wall-clock expiry, host-sleep checks, retry-delay waits, and durable partial-write receipt reconciliation.
- **`RC6` (Resume or derive a new run — grant boundary only):** Package enforces one-use `Grant` (`Fresh -> Held -> Spent`); resume, rerun carryover, provenance, and CLI/GraphQL parity remain pending downstream.
- **`RC7` (Review requests changes — output boundary only):** Package enforces strict Codex `Approved` boolean JSON validation (including `approved = false` and duplicate/extra/truncated rejections); gate topology, invalidation, canonical finding sets, and loop convergence remain pending downstream.
- **`RC1`, `RC2`, `RC4`:** Owned by `runstore`/`catalog`/`runstate`/`runhost` and future scheduler/remote stages outside this package.

### P6 service and plugin gates (`docs/migration/service.md` and `service.tsv`)

- **`impl-plans/active/p6-plugin-host-catalog.md:325` (`dispatch`, later correction at `:1221` confirming IMPL-07 gaps stayed open):** *Package tests* retain both primary and close `agent.Error_Kind` independently (`lifecycle.odin`, `tests/assessment/`), set `cleanup_failed`, block publication on close error, mark charged non-OK runs unresolved, and verify slow `ignore_term`/`group_holder` process-group teardown and `/dev/fd` baseline restoration (`fixture_test.odin`). *Pending downstream:* durable restart reconciliation.
- **`impl-plans/active/p6-plugin-host-catalog.md:1162` (`dispatch`, later corrections at `:1171` Array Gather durable recovery and `:1221`) and `impl-plans/active/p6-server-http-graphql.md:594, 649, 814, 825, 903` (`dispatch`, later corrections at `:905` owned ingress and `:969`):** *Package tests* enforce single-writer grant/lifecycle fences and typed route binding; durable SQLite claims, competing-owner contention, CLI/GraphQL parity, and restart recovery remain pending in `runstate`/`runstore`/`runhost` and R6 service stages.
- **`impl-plans/active/p6-plugin-host-catalog.md:196, 331–387, 719–742` (`provider`):** Connector-specific operations and credential renewal remain outside `odin/agentpolicy` and open downstream.
