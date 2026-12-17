APPROVED

# Design review: `odin/agentpolicy/design.md` (R4 agent policy and single-turn consumer)

Independent design and proof review for `odin/agentpolicy` in Riela session
`noko-agentpolicy-session-3`. The amended `odin/agentpolicy/design.md`
(`c39ae77832800a195d0d693e4512c6266b24732c90938e59b6f516b928efc2b5`) was
re-audited against F1–F4 from the prior rejection, `docs/migration/{README,runtime,recovery-cases,service,replacements,implementation-order}.md`,
the migration TSV ledgers (`references.tsv`, `riela.tsv`, `capabilities.tsv`,
`cli-differences.tsv`, `deferred.tsv`, `replacements.tsv`, `service.tsv`),
durable archived sources under `.raven/durable/evidence.6pu_ekhj/{noko,riela}/`,
pinned `vendor/miko/{agent,claude,codex,process,wire}`, `odin/flowrun/design.md`,
prior logs (`.raven/noko-agentpolicy-record.log`, `.raven/noko-agentpolicy-check.log`),
and the existing package files under `odin/agentpolicy/`.

Only reviewer-owned `odin/agentpolicy/design-review.md` and
`odin/agentpolicy/proofs/Agentpolicy.lean` were updated.
`odin/agentpolicy/design.md`, `odin/agentpolicy/*.odin`, `odin/agentpolicy/worker/`,
`odin/agentpolicy/replay/`, `vendor/miko/`, and repository gates were left untouched.

## Summary of decision

**Approved (`when.approved = true`), scoped to the `design-review` and Lean proof stage.**
All four prior findings (F1–F4) are unambiguously and exhaustively resolved in
`odin/agentpolicy/design.md`, and `odin/agentpolicy/proofs/Agentpolicy.lean`
(`b370e31b85c3660fd7d39f2392fe79c27e5572c547f25456349b72b5555010cb`) has been
updated and proven cleanly through `.raven/raven lean prove` (`1743 declarations,
737 theorems, only propext/Classical.choice/Quot.sound`, zero `sorry`/postulates).

Stage approval authorizes only advancing to implementation and testing to align
native code, tests, and gates with this contract. The package implementation and
command gate remain **open** until:
1. `odin/agentpolicy/assessment.odin` and `odin/agentpolicy/assessment_test.odin:26,82`
   are aligned to F3 (promoting fresh `Available` with an exhausted active window
   to `Limit_Hit`), and
2. `odin/agentpolicy/check.py` (Lean/Odin differential across all 9 fresh
   `assess` rows and 10 settlement rows, complete allocation-failure coverage,
   worker fixtures, full model/replay, and remaining negative controls) passes
   independently.

## Resolution of F1–F4 and Lean proof coverage

- **F1 (Resolved — valid-but-unmeasured empty credits):** `design.md` lines
  339–343, 350–369 specify that when `has_credits` is false credit storage is
  ignored; when true a valid unit and known presence bits are required and
  amounts are validated only for present fields; `credits.present = {}` is
  valid-but-unmeasured (retained on fresh assessments, zeroed absent fields,
  counted as `Measured credits = No`); any nonempty mask counts as measured
  (even zero balance or `unlimited = false`). `Agentpolicy.lean` models
  `SubSnapshot.creditsMeasured` and `Assessment.hasCredits` separately from
  `hasCredits`/`creditsValid`, and proves `assess_no_credits_ignores_credit_storage`,
  `assess_invalid_snapshot_before_status`, `assess_explicit_nonfresh_zeroed`,
  `assess_unmeasured_no_windows_unavailable`, `assess_unmeasured_all_elapsed_expired`,
  and `assess_credits_only_no_percentage`.
- **F2 (Resolved — fresh explicit `Limit_Hit` always reports zero remaining):**
  `design.md` lines 358–363, 370 specify that every valid fresh explicit source
  `Limit_Hit` returns `Assessment_Status = Limit_Hit`, `has_remaining = true`,
  `remaining_bps = 0` across all four window/credit subcases (active windows,
  no active windows with measured credits, zero windows without credits, and
  all-elapsed windows without credits), while retaining supplied credits/windows.
  Credits alone still never yield a percentage (`Available` + no active windows
  + measured credits -> `Available`, `has_remaining = false`, `remaining_bps = 0`).
  `Agentpolicy.lean` proves `assess_fresh_limit_hit_always_zero` (covering all
  four rows simultaneously) and `assess_fresh_source_limit_hit_forces_zero`.
- **F3 (Resolved — exhausted active window promotes `Available` to `Limit_Hit`):**
  `design.md` lines 364–365, 371–374 specify that for fresh `Available`, any
  active window with `hit = true` or `utilization_bps = 10000` (`m = 0`)
  promotes `Assessment_Status` to `Limit_Hit` with `has_remaining = true`,
  `remaining_bps = 0`, matching Rust
  `crates/ai-agents/noko-ai-agents/src/utilities/usage/mod.rs:440–449,513–517`.
  All 9 rows of the fresh table partition the 16 `(status × window-state ×
  measured-credits)` combinations disjointly and exhaustively. `Agentpolicy.lean`
  proves `assess_fresh_available_active_zero_promotes_limit_hit`,
  `assess_fresh_available_active_positive`, and `assess_measured_zero_gives_10000`.
  *(Follow-up for implementation: align `assessment.odin` and
  `assessment_test.odin:26,82`.)*
- **F4 (Resolved — exact 10-row settlement precedence for `result_out_of_memory`):**
  `design.md` lines 261–281 specify `result_out_of_memory` (from Approved JSON
  parse `.Memory` or the worker allocation probe in either output mode) at
  priority row 7 — strictly after latched stop (1), final sampled stop (2),
  contract violation (3), primary error (4, including primary `OutOfMemory`),
  close error (5), and non-`End_Turn` stop class (6), and strictly ahead of
  `Invalid_Result` (8), `Invalid_Usage` (9), and `Ok` (10), matching
  `lifecycle.odin:78–103` and `worker/execute.odin:183–197`. `Agentpolicy.lean`
  adds `FinishFacts.resultOutOfMemory`, updates `classifyFacts` and
  `classify_ok_iff`, and proves `classify_latched_stop_beats_result_oom`,
  `classify_final_stop_beats_result_oom`,
  `classify_contract_violation_beats_result_oom`,
  `classify_primary_err_beats_result_oom`,
  `classify_close_err_beats_result_oom`,
  `classify_non_end_turn_beats_result_oom`,
  `classify_result_oom_beats_output_and_usage`, and
  `finish_result_oom_blocks_publication`.

### Proof scope vs native behavior

`odin/agentpolicy/proofs/Agentpolicy.lean` proves mathematical contract
properties over the abstract models of:
1. 14-vendor capability boundaries and fail-closed authority intersection (I1),
2. Full-range `UInt64`/`UInt32` checked increments, worst-case 6x JSON prompt
   expansion within the 1 MiB frame cap, and `UInt64` monotonic clock / backstop
   bounds up to `2^64 - 1` (I5),
3. Grant/Run single-writer lifecycle monotonicity, ticket identity, drain
   requirement, terminal absorption, 10-row settlement precedence, concurrent
   primary+close error retention, and publication conjunction across arbitrary
   finite action traces (I2–I5), and
4. Pure zero-IO subscription `assess` validation order, pre-fresh zeroing,
   `UInt64` TTL freshness, window reset filtering, and all 9 rows of the fresh
   table (I5).

Lean proofs do **not** establish Odin compilation, pointer/alias safety, atomics,
allocator behavior, UTF-8/JSON decoding, Darwin syscalls/process-group reaping,
or pinned `vendor/miko` runtime behavior. Those remain obligations of native
debug/optimized tests, allocation-failure probes, Quint+ITF replay, Lean/Odin
differential vectors, and offline worker fixture tests.

## Verification evidence (Session 3 approval pass)

| Item | Value |
| --- | --- |
| Session | `noko-agentpolicy-session-3` |
| `design.md` SHA-256 | `c39ae77832800a195d0d693e4512c6266b24732c90938e59b6f516b928efc2b5` |
| `proofs/Agentpolicy.lean` SHA-256 | `b370e31b85c3660fd7d39f2392fe79c27e5572c547f25456349b72b5555010cb` |
| Lean prove & axiom audit | Foreground `.raven/raven lean prove odin/agentpolicy/proofs/Agentpolicy.lean` using checkout-hashed isolated scratch (`scripts/odin_paths.py`, cleaned on exit). Complete log: `.raven/agentpolicy-review-s3-approve/prove.log`, exit `0`: `axiom audit ok: odin/agentpolicy/proofs/Agentpolicy.lean (1743 declarations, 737 theorems, only propext/Classical.choice/Quot.sound)` |
| Forbidden-token scan | Zero `sorry`/`admit`/`axiom`/`native_decide`/`implemented_by`/`extern`/`unsafe`/`opaque`/`partial` declarations in `Agentpolicy.lean` (only header comment line 48) |
| Package boundary check | `deps.py` exit `0` across all three entries: `odin/agentpolicy` imports only `vendor/miko/agent`; `odin/agentpolicy/replay` imports only `odin/agentpolicy`, `vendor/miko/agent`, `vendor/raven/quint-odin`; `odin/agentpolicy/worker` imports only `odin/agentpolicy` and `vendor/miko/{agent,claude,codex,process,wire}` (zero imports of `odin/cmd`, `odin/flowrun`, `odin/adapter`, SQLite, network, or UI) |
| TSV ID cross-check | Independent Python verification of `design.md` replacement table against `capabilities.tsv` (19 excluded `agents` rows) ∪ `replacements.tsv` (9 `provider` rows) and `deferred.tsv`: `24/24` exact legacy IDs, `0` missing, `0` extra, `0` gate mismatches |
| Prior `.raven/noko-agentpolicy-record.log` | Exit `0` (prior Session 2 record passed; no compilation failures) |
| Prior `.raven/noko-agentpolicy-check.log` | Exit `1`: `verify-design.sh recheck` exit `0`, 54 native unit tests passed in `-o:none`/`-o:speed`, Quint `check` + 18 `_run$` tests + 1000-trace replay (`leaks=0 bad_frees=0`) exit `0`, 7 replay negative controls passed; `check.py` exited `1` because Lean/Odin differential, full allocation-failure coverage, worker fixtures, full model/replay, and remaining negative controls remain open |
| Design retry baseline log | `.raven/agentpolicy-design.vn81vqqo/unit.log` (54 existing package tests passed, exit `0`, still containing the two pre-F3 assertions in `assessment_test.odin:26,82`) and `.raven/agentpolicy-design.vn81vqqo/design.log` (exit `0`) |

## Evidence mapping (`references.tsv` and `riela.tsv`)

| Index / Source path | Inspected durable path | Decision, alternatives & observable outcome |
|---|---|---|
| `references.tsv`: `design-docs/specs/design-aiagents-acp.md`, `design-docs/specs/design-muse-acp-and-unified-usage.md`, `impl-plans/active/{p6-acp-agents-typed-providers,muse-03..07}.md` | `.raven/durable/evidence.6pu_ekhj/noko/crates/ai-agents/noko-ai-agents/src/{core/vendor.rs,utilities/usage/mod.rs}` and `crates/services/noko-adapter/src/agent_routes.rs` | Retained exact 14-vendor `Vendor::ALL` catalog (`vendor/miko/agent/catalog.odin`) and 6 subscription usage providers (`ClaudeCode`, `Codex`, `KiroAcp`, `MuseAcp`, `Antigravity`, `Gemini`), superseding earlier 9/13-vendor plan counts. Kept Cursor / CursorAcp / CursorApi, Claude / Anthropic, Gemini / Antigravity, and OpenAI / OpenRouter distinct with no substitution. Kept `Decision_Provider { Unspecified, TypeSafe, OpenRouter }` independent with no JSON-prompt downgrade. Aligned F3 `Available -> Limit_Hit` promotion with Rust `utilities/usage/mod.rs:440–449,513–517` while tightening explicit `hit = false` at 10000 bps so zero capacity cannot hide behind `Available`. Rejected alternatives: parallel Miko copy, modifying `odin/adapter`, or rejecting valid empty credits objects. |
| `riela.tsv`: `design-docs/specs/design-open-model-provider-routing.md`, `design-docs/specs/design-agent-prompt-overflow-guard.md`, `impl-plans/completed/prompt-overflow-guard-04-failure-kind-consumers.md` (lines 94–111) | `.raven/durable/evidence.6pu_ekhj/riela/Sources/RielaAdapters/{AgentGatewayNodeAdapter.swift,AgentGatewayACPV2Turn.swift,GatewayTurnLifetime.swift}` | Separated vendor identity from transport selection (`gatewayVendor`, lines 788–803) and rejected unknown/extra fields fail-closed. Preserved `.accepted` vs `.update` vs `.finished` stop-evidence separation (`AgentGatewayACPV2Turn.swift:58–64`) and synchronous drain-through-shutdown (`GatewayTurnLifetime.swift`) inside pinned `vendor/miko` + `worker.execute` rather than porting Riela gateways or exposing open `Session_Config`. |

## Ledger cross-checks (`capabilities.tsv`, `cli-differences.tsv`, `deferred.tsv`, `replacements.tsv`)

- **`capabilities.tsv` (`agents` route, 100 rows: 62 ported, 19 replaced, 19 excluded):**
  Every item starts unverified in Odin until backed by consumer evidence. This
  package delivers headless R4 policy, grant/lifecycle/accounting, and single-turn
  `odin/agentpolicy/worker` execution for `claude-code` (`Text`) and `codex`
  (`Text`, `Approved`). The 12 blocked transports, `Decision`, `Subscription_Fetch`,
  model listing, transcription, tools/MCP, and session reuse remain blocked and open.
- **`cli-differences.tsv`:** `noko provider save` (`agents`) and `noko model show`
  (`triage`) remain pending downstream catalog/CLI surfaces.
- **`deferred.tsv` and `replacements.tsv` (24 exact excluded IDs in `design.md`):**
  All 24 IDs (19 `agents`-routed exclusions including 3 Phase 8 rows in
  `deferred.tsv` — `bundle`, `control`, `service` — plus all 9 `provider`-gate
  rows in `replacements.tsv`, deduplicated to 24 unique IDs) are recorded verbatim
  in `design.md` with gate, consumer, and required fixture, and **every outcome
  remains open** (no historical exclusion inherited). In particular, the `provider`
  gate requires downstream model/cost discovery through Miko plus scripted
  Claude/Codex turn, cancellation, one-charge, and Lean/Odin differential fixtures.

## Recovery cases (`docs/migration/recovery-cases.md`, RC1–RC7)

- **`RC3` (Prompt overflow during stall recovery — directly applicable):**
  *Current package checks:* Bounded local prompt cap (`1..65536` bytes, proven
  6x expansion `< 1 MiB` frame in `prompt_worst_case_fits_frame`), pre-launch
  `Invalid_Input` with zero charges, distinct classification of local rejection,
  `Timeout`, driver failure, `result_out_of_memory`, conservative `unresolved`
  flagging, no prompt echoing, and at-most-once usage accounting. *Pending
  consumer tests:* `codexturn` redacted handover assembly and provider overflow
  fixtures, `runstate`/`runhost` heartbeat-only/fenced-attempt/explicit-retry
  tests, and `agentusage` duplicate/reverse-order replay.
- **`RC5` (Deadline after a partial write — local single-attempt boundary):**
  *Current package checks:* Single monotonic attempt deadline with no renewal,
  backward-clock expiry (`sampleClockU64_spec`), `retry.max_attempts = 1`, and
  conservative `unresolved` marking without automatic retry or vendor fallback.
  *Pending consumer tests:* Cross-restart wall-clock expiry, host-sleep checks,
  retry-delay waits, and durable partial-write receipt reconciliation.
- **`RC6` (Resume or derive a new run — grant boundary only):** One-use `Grant`
  (`Fresh -> Held -> Spent`) with no reconstruction after spend; resume, rerun
  carryover, provenance, and CLI/GraphQL parity remain downstream.
- **`RC7` (Review requests changes — output boundary only):** Strict Codex
  `Approved` boolean JSON validation without exposing unchecked JSON; gate
  topology, invalidation, finding sets, and loop convergence remain downstream.
- **`RC1`, `RC2`, `RC4`:** Owned by `runstore`/`catalog`/`runstate`/`runhost`
  and future scheduler/remote stages outside this package.

## P6 service and plugin gates (`docs/migration/service.md` and `service.tsv`)

- **`impl-plans/active/p6-plugin-host-catalog.md:325` (`dispatch`, later
  correction at `:1221` confirming IMPL-07 stayed open):** Historical
  `agent host close failed` lacked close-error retention. `design.md` and
  `Agentpolicy.lean` (`primary_and_close_both_survive`, `classify_ok_iff`) retain
  primary and close `agent.Error_Kind` independently with `cleanup_failed`, block
  publication on close error, and mark charged non-OK/uncertain runs unresolved.
  *Package tests* cover pure dual-error injection; slow/unclean child teardown
  fixtures and durable restart reconciliation remain pending in `check.py` and
  downstream hosts.
- **`impl-plans/active/p6-plugin-host-catalog.md:1162` (`dispatch`, later
  corrections at `:1171` Array Gather durable recovery and `:1221` gate
  reconciliation) and `impl-plans/active/p6-server-http-graphql.md:594, 649,
  814, 825, 903` (`dispatch`, later corrections at `:905` owned ingress and
  `:969` citation corrections):** Package enforces single-writer final-authority
  linearization, single-use grant consumption, and typed route binding; durable
  SQLite claims, CLI/GraphQL parity, competing-owner contention, and restart
  recovery remain pending in `runstate`/`runstore`/`runhost` and R6 service stages.
- **`impl-plans/active/p6-plugin-host-catalog.md:196, 331–387, 719–742`
  (`provider`):** Connector-specific operations and credential renewal remain
  outside R4 `odin/agentpolicy` scope and open downstream.
