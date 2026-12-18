APPROVED

# Design review: `odin/codexturn/design.md` (R4 local Codex turn through Noko)

Independent design review and Lean 4 formalization for `odin/codexturn` in Riela
session `noko-codexturn-session-5`. Audited `odin/codexturn/design.md`
(`acd6a67e4922b117737f162eb657d89be8d692e930d7378066ffec1b3ee5539d`) against
`AGENTS.md`, `odin-package-design`/`odin-coding`/`raven-lean`/`raven-quint`
skills, `odin/flowrun/design.md`, `odin/agentpolicy/{admission,catalog,clock,control,grant,lifecycle,usage}.odin`,
`odin/agentpolicy/worker/{execute,result}.odin`, `odin/aicli/{decide,host_darwin,machine,render,run,types}.odin`,
`odin/flowrun/{cli,decide,host_darwin,machine,run,types}.odin`, `odin/cliargs/cliargs.odin`,
`odin/cmd/noko/main.odin`, pinned `vendor/miko/{agent,codex}`,
`docs/migration/{README,recovery-cases,service,replacements}.md`, the migration
TSVs (`references.tsv`, `riela.tsv`, `capabilities.tsv`, `cli-differences.tsv`,
`deferred.tsv`, `replacements.tsv`, `service.tsv`, `issues.tsv`), and archived
durable sources under `.raven/durable/evidence.6pu_ekhj/{noko,riela}/`.

Only reviewer-owned `odin/codexturn/design-review.md` and
`odin/codexturn/proofs/Codexturn.lean` were created. `odin/codexturn/design.md`,
`odin/agentpolicy/`, `odin/adapter/`, `odin/aicli/`, `odin/cliargs/`,
`odin/flowrun/`, `odin/cmd/noko/`, `vendor/miko/`, and repository gates were
left untouched.

## Summary of decision

**Approved (`when.approved = true`), scoped strictly to the `design-review` and
Lean proof stage.** `odin/codexturn/design.md` specifies a coherent, fail-closed,
idiomatic Odin boundary exposing pinned Miko Codex as a real second route for
both `noko ai run` and `noko workflow run` without duplicating `agentpolicy`,
`agentpolicy/worker`, or Miko Codex, and without breaking existing Claude,
file-only workflow, help, version, or sibling commands.

`odin/codexturn/proofs/Codexturn.lean`
(`d6f37959493e22085eca3d18574f10300cea1df3d8af2d5a01769df886b9ba36`) was authored
and proven cleanly through `.raven/raven lean prove` (`951 declarations, 398
theorems, only propext/Classical.choice/Quot.sound`, zero `sorry`, zero
postulates, zero `native_decide`).

Stage approval authorizes advancing to implementation, Quint modeling, external
Odin ITF replay, negative controls, and offline fixture verification only. All
implementation, CLI, provider, and downstream service gates remain **open**.

## Design audit and implementation notes (non-blocking)

The contract has no blocking contradictions or missing safety boundaries:

- **Single shared boundary and closed worker dispatch:** Placing pure
  single-writer transitions and Darwin filesystem/monitor host mechanics in one
  package `odin/codexturn` imported by `odin/aicli` and `odin/flowrun` (with no
  reverse imports, no edits to `odin/cliargs`, `odin/adapter`, `odin/agentpolicy`,
  or `vendor/miko`, and exclusive use of `odin/agentpolicy/worker/execute.odin`'s
  closed vendor switch) obeys `odin-package-design` and prevents fabricated
  Claude-shaped `adapter.Step_Outcome` evidence.
- **Authority, canonical path isolation, and identity mapping:** Explicit
  `--authorize-launch` plus separate `--restricted-profile`, Darwin `stat`/`access`/`realpath`
  canonical checks, disjoint private `HOME` and `CODEX_HOME` strictly below
  `cwd` (including `(st_dev, st_ino)` alias rejection), placeholder-discarded
  static `policy.resolve` preflight, and real prompt+ticket re-resolution before
  `policy.grant_issue` align with `odin/agentpolicy/admission.odin` and
  `vendor/miko/codex/options.odin`. AI ticket `(1,1,1,1,1,1; serial=1)` and
  workflow ticket `(run_id, 1, serial, serial, u64(step)+1, u64(node)+1; serial)`
  satisfy `agentpolicy.ticket_valid` without wrap (`workflowTicket_valid`).
- **Synchronization, deadline, and bounded memory:** Owned joinable monitor
  thread with readiness handshake, `<= 20 ms` polling, cross-thread writes
  limited to atomic `control_cancel`/`control_revoke`, separate atomic latch for
  outer timeout prior to cancellation, subtraction-only `u64` monotonic clock
  guards, fixed buffers (`65536` assembly, `65537` stdin, `256` usage slots,
  `256` format buffer, plus `flowrun`'s existing `2 x 196633` and `8 x 4096`),
  and explicit wiping on release match `agentpolicy/control.odin` and
  `flowrun/run.odin`.
- **Usage reporting:** Pinned `vendor/miko/codex/frames.odin:622–669` parses
  exactly the six integer fields (`Input`, `Output`, `Cached_Input`, `Total`,
  `Reasoning_Output`, `Context_Window`) and no `Cost_USD`, matching the bounded
  `--usage` line format and in-memory presence-mask retention.

Non-blocking notes for implementation (Terra) to honor cleanly:

1. **`odin/cmd/noko/main.odin` and `aicli.Decision_Kind` / `RUN_ITEMS`:**
   `odin/cmd/noko/main.odin:38–48` allocates `[aicli.RUN_ITEMS]cliargs.Item`
   (currently `7`) and appends `DISCOVERY` whenever `aicli.decide(tail, items[:]).kind == .Help`.
   Return a distinct `Decision_Kind` (e.g., `.Codex_Help`, not `.Help`) for
   sole `--codex-help` so `cmd/noko/main.odin` stays untouched and does not
   append `DISCOVERY`, and widen `RUN_ITEMS` (or use dedicated fixed storage for
   the 10 Codex options after `--codex PATH`).
2. **`cliargs.parse` strictness in `aicli/decide.odin`:** `odin/cliargs/cliargs.odin`
   accepts `--opt=value` (`Long_Attached`), single-dash `"-"` as a non-flag-like
   value (`flaglike` requires `len >= 2`), and `--help`/`-h` anywhere (returning
   `Outcome.Help`), and does not scan NUL bytes. `aicli/decide.odin`'s Codex
   branch must explicitly reject `Long_Attached`, empty/`"-"`/dash-leading
   values, NUL bytes, and `.Help` from `cliargs.parse` before/around dispatch.
3. **`Hooks` revocation reader:** `design.md` lines 158, 166, 168, 174, and 346
   require `Revoked > Cancelled > Timeout` priority and observing
   `job_stop_requested` separately from host signals. Expose a `revoked` reader
   alongside `cancelled` in `Hooks` (or a combined stop-kind reader) so the
   monitor invokes `control_revoke` vs `control_cancel` accurately.
4. **Post-send tool item vs approval request in pinned `vendor/miko/codex`:**
   Approval server requests emit `agent.Event{kind = .PermissionDenied}`, which
   `worker` latches as `Stop_Cause.Permission_Denied` (`denied`, beating
   `unknown_outcome`). By contrast, a post-send tool item notification
   (`item/started` with `commandExecution`, etc.) calls `fail(c, .Unsupported)`
   in `vendor/miko/codex/machine.odin:561–562,644–646`, returning
   `Agent_Error{kind = .UnsupportedCapability, unknown_outcome = true}` with
   `state.cause == .None`. Under `design.md` item 7, that post-send case prints
   `ambiguous` while preserving `primary = .UnsupportedCapability` in the typed
   result; pre-send `UnsupportedCapability` (or `Permission_Denied`/`Tool_Stop`)
   prints `denied`.
5. **`odin/flowrun` failure preservation and deadline bound:** Keep
   `odin/flowrun/machine.odin`, `flowrun.qnt`, `proofs/Flowrun.lean`, and
   `odin/flowrun/replay/` untouched. Freeze the first Codex failure code and
   copied receipt on `Runner`/`Run_Result` before draining siblings, and enforce
   `1..300000` ms on Codex workflow runs while retaining `1..86399000` ms for
   Claude and file-only runs.
6. **Inventory table label (editorial):** `design.md:447` lists
   `vemna-feature:app-web.md:S8. Web API projection, route table, console GraphQL provider`
   under `service`; in `docs/migration/deferred.tsv:33` it is Phase 8 journey
   `service` (`deferred service`, parallel to lines 439–440). The exact legacy
   ID, journey, consumer check, and **open** status are preserved accurately.

## Verification evidence and digests

| Item | Value |
| --- | --- |
| Session | `noko-codexturn-session-5` |
| Checkout `HEAD` | `037b0c03f9396c43f37e52cfb46e0510c5cc7560` |
| Submodule pins | `vendor/miko` `ab350540…`, `vendor/odin-graphql` `0eb0e4f3…`, `vendor/odin-http-client` `28b13d65…`, `vendor/raven` `bebee8a5…` |
| Toolchain | Odin `dev-2026-12-nightly:709b1cf`, Quint `0.35.0`, Lean `4.36.0` |
| `design.md` SHA-256 (unchanged) | `acd6a67e4922b117737f162eb657d89be8d692e930d7378066ffec1b3ee5539d` |
| `proofs/Codexturn.lean` SHA-256 | `d6f37959493e22085eca3d18574f10300cea1df3d8af2d5a01769df886b9ba36` |
| Lean prove & axiom audit | Foreground `.raven/raven lean prove odin/codexturn/proofs/Codexturn.lean` in checkout-hashed isolated scratch (`python3 -B scripts/odin_paths.py`, cleaned on exit). Complete log: `.raven/codexturn-review/prove.log`, exit `0`: `axiom audit ok: odin/codexturn/proofs/Codexturn.lean (951 declarations, 398 theorems, only propext/Classical.choice/Quot.sound)` |
| Forbidden-token scan | `.raven/codexturn-review/tokens.log`: zero `sorry`/`admit`/`axiom`/`native_decide`/`implemented_by`/`extern`/`unsafe`/`opaque`/`partial` declarations (matched header comment line 39 only) |
| Digests log | `.raven/codexturn-review/digests.log` |
| Baseline package dependencies | `.raven/codexturn-review/deps.log` (`deps.py` exit `0`): `odin/agentpolicy` imports only `vendor/miko/agent`; `odin/agentpolicy/worker` imports `odin/agentpolicy` and `vendor/miko/{agent,claude,codex,process,wire}`; `odin/aicli` and `odin/flowrun` currently import `odin/adapter` + Claude only; `odin/cliargs` remains import-free |
| Independent inventory verification | `.raven/codexturn-review/inventory.log`, exit `0`: SHA-256 matched all 9 cited Noko and 5 cited Riela durable documents (`14/14`); union of excluded `agents` rows (`19`) and `provider`-gate replacements (`9`) equals `24` unique exact IDs, all present in `design.md` |
| Prior design check log | `.raven/codexturn-design.yjYpybj5` inspected (`exit=0`, `IDs 24 errors []`) |
| Prior record / check logs | `.raven/noko-codexturn-record.log` and `.raven/noko-codexturn-check.log` absent in this fresh session (no prior compilation failures) |

## Theorem coverage (`odin/codexturn/proofs/Codexturn.lean`, namespace `Codexturn`)

1. **Tickets, identity widening, checked counters, and `UInt64` clock guards:**
   - `aiTicket_valid`, `workflowTicket_valid`, `workflowTicket_step_no_wrap`,
     `workflowTicket_injective_serial`
   - `canAddEventU32_iff`, `addEventU32_no_wrap`, `canAddBytesU64_iff`,
     `addBytesU64_no_wrap`
   - `remainingU64_spec`, `remainingU64_pos_and_bounded`,
     `remainingU64_regression_none`, `remainingU64_equality_none`,
     `remainingU64_max_clock_safe`
2. **RC3 bounded redacted handover assembly (including exact equality):**
   - `decDigits_pos`, `decDigits_le_20`, `handoverSuffixLen_bounds` (`19..38`
     bytes for positive `UInt64`), `assembleFit_iff`
   - Exact equality witnesses: `assembleFit_exact_65536_plain`,
     `assembleFit_exact_65536_handover_min` (`65517 + 19 = 65536`),
     `assembleFit_exact_65536_handover_max` (`65498 + 38 = 65536`)
   - Overflow and invalid-prior rejection: `assembleFit_65537_rejected`,
     `assembleFit_zero_prior_rejected`, `assembled_worst_case_fits_miko_frame`
     (`6 * outLen + 1024 < 1_048_576`)
3. **Stop priority, failure precedence, and success conjunction:**
   - `sampleStop_revoked_wins`, `sampleStop_cancelled_beats_expired`,
     `sampleStop_none_iff`
   - `factsVerifySuccess_iff_classify_ok`, `latched_stop_wins`,
     `inconsistent_identity_maps_internal`, `unknown_outcome_maps_ambiguous`,
     `codex_definitive_maps_provider_error`,
     `startup_protocol_definitive_maps_protocol`,
     `close_alone_maps_cleanup_failed`, `stopping_cannot_verify`
4. **Single-writer turn state machine (`begin`, `enter`, `observe`, `stop`,
   `finish`) over arbitrary finite action lists from `initState`:**
   - Core preservation: `initState_inv`, `step_preserves_inv`,
     `runTrace_preserves_inv`, `reachable_inv`
   - Entry/terminal bounds & unique execute permission:
     `reachable_entries_and_terminals_le_one`,
     `reachable_done_iff_terminal_one`, `step_execPerm_eq_entries_diff`,
     `trace_execPerms_eq_entries_diff`, `trace_at_most_one_execPerm`,
     `accepted_return_gives_exact_one_terminal`
   - Denial before child creation & in-turn refusal contrast:
     `reachable_preflight_denial_zero_entries`,
     `in_turn_permission_refusal_witness`
   - Malformed event rejection & ticket isolation:
     `observe_malformed_rejects_and_stops`, `observe_foreign_ticket_identity`,
     `wrong_ticket_inert_enter`, `wrong_ticket_inert_stop`,
     `wrong_ticket_inert_finish`, `premature_finish_inert`
   - Publication, usage, stopping, uncertainty (no retry on ambiguity), and
     terminal absorption: `reachable_usage_implies_verified_publication`,
     `reachable_publication_implies_verified`,
     `finish_from_stopping_cannot_publish`, `done_absorbs_step`,
     `done_absorbs_trace`, `uncertainty_forbids_publication_and_future_entry`
5. **Workflow coordinator per-serial usage ledger (256 slots):**
   - `ledger_prior_success_survives_stop`, `ledger_late_drained_inert`,
     `ledger_accept_idempotent`, `ledger_accept_other_preserved`

### Proof scope vs native behavior

`Codexturn.lean` proves abstract mathematical properties of the state machine,
checked unsigned arithmetic, RC3 length fit, failure precedence, and ledger
isolation. It does **not** establish Odin compilation, pointer/alias lifetime,
atomic memory ordering, monitor thread creation/join, allocator unwind,
UTF-8/JSON decoding, Darwin `stat`/`access`/`realpath`/signal syscalls, or
pinned `vendor/miko/codex` subprocess/pipe behavior. Those remain mandatory
obligations of the Quint Rust model, external Odin ITF replay with semantic
negative controls, debug/optimized memory-failure suites, `deps.py` audits, and
offline linked `odin/cmd/noko` fixture tests.

## Evidence mapping (`references.tsv` and `riela.tsv`)

| Index / Archived docs | Inspected durable crates & sources (`a5e62e1` / `627cecc`) | Replacement decision, alternatives & remaining gaps |
| --- | --- | --- |
| `references.tsv`: `design-docs/specs/design-aiagents-acp.md`, `impl-plans/active/p2-aiagents-codex-antigravity.md`, `impl-plans/completed/p2-09-codex-driver.md`, `impl-plans/active/p6-acp-agents-typed-providers.md`, `impl-plans/active/muse-04-unified-usage.md` | `.raven/durable/evidence.6pu_ekhj/noko/crates/ai-agents/noko-ai-agents/src/driver/codex/{session.rs:158–178,203–212,306–315,422–469, mapper.rs:108–120, home.rs:155–168, appserver.rs:75–88}` and `crates/services/noko-adapter/src/{agent_routes,permission,worker_exec,stdio_framing}.rs` | Keep correlated `app-server` JSON-RPC framing, isolated `CODEX_HOME`, `turn/interrupt` settlement, and final-snapshot token usage through pinned `vendor/miko/codex` + `agentpolicy/worker`. Replace long-lived session reuse, ambient home/auth staging/write-back, interactive permission prompts, and separate worker transport with one ephemeral restricted turn and fail-closed denial. Rejected alternatives: routing Codex through `odin/adapter.Step_Outcome` (fabricates Claude evidence and drops policy ticket/usage) or writing a parallel JSON-RPC client. Remaining gap: subscription fetch/billing, live auth/login, and model/provider catalog discovery stay out of scope and open. |
| `references.tsv` & `riela.tsv`: `design-docs/specs/design-node-stall-recovery.md`, `impl-plans/active/p4-node-stall-recovery.md`, `design-docs/specs/design-agent-prompt-overflow-guard.md`, `impl-plans/completed/prompt-overflow-guard-04-failure-kind-consumers.md:94–111`, `design-docs/specs/design-codex-unified-exec-event-blackout.md`, `design-docs/specs/design-codex-unified-exec-stall-followup.md`, `impl-plans/completed/codex-unified-exec-stall-followup.md` | `.raven/durable/evidence.6pu_ekhj/noko/crates/core/noko-runner/src/runner/dispatch/handover.rs` and `.raven/durable/evidence.6pu_ekhj/riela/Sources/RielaAdapters/{AgentGatewayNodeAdapter.swift:150–165,228–240, AgentGatewayACPV2Turn.swift:50–98, GatewayTurnLifetime.swift:1–50}` and `Sources/RielaCore/DeterministicWorkflowRunner+PromptGuard.swift:1–50` | Keep strict separation of local prompt overflow vs provider rejection vs deadline/silence vs workflow step limit, and retain executor ownership through synchronous teardown (`GatewayTurnLifetime.swift`) via foreground Miko shutdown and joined monitor threads instead of an ACP bridge. Replace predecessor transcript handover and disk spill with bounded redacted `previous_attempt=N` assembly (`<= 65536` bytes) to avoid spilling secret-bearing prompts. Explicit remaining gap: pinned `vendor/miko/codex` exposes `.Codex` without a structured prompt-overflow subtype, so provider-side overflow classification remains open without fragile prose parsing. |

## Ledger cross-checks (`capabilities.tsv`, `cli-differences.tsv`, `deferred.tsv`, `replacements.tsv`, `issues.tsv`)

- **`capabilities.tsv`:** `vemna-plan:active:p2-aiagents-codex.md` and
  `vemna-feature:agent-gateway.md:Codex vendor: current approach and the ACP-adapter approach`
  start unverified in Odin and remain **open** until both `noko ai run --codex`
  and `noko workflow run --codex` offline acceptance runs pass. `cli:hook codex`
  remains separate and open.
- **`cli-differences.tsv:58–59`:** `noko model show` (`triage`) and
  `noko provider save` (`agents`) remain open in catalog/configuration stages;
  no implicit model discovery is introduced here.
- **`replacements.tsv` and `deferred.tsv` (24 exact excluded IDs):** All 24 IDs
  (the union of all 19 `agents`-routed exclusions in `capabilities.tsv`,
  including 3 Phase 8 rows in `deferred.tsv`, plus all 9 `provider`-gate rows in
  `replacements.tsv`) are explicitly listed in `design.md` with exact ID, gate,
  consumer, and required fixture, and **all 24 remain open** with zero inherited
  waivers.
- **`issues.tsv`:** `GAP-P716C3A-02` (`line 2135`) and `GAP-P7H1-03`
  (`line 3071`) documented load-sensitive timing flakes in Rust `noko-adapter`
  Codex cancellation/monitoring tests; `design.md` rightly requires
  deterministic marker barriers and owned bounded watchdogs rather than sleeps.

## Recovery cases (`docs/migration/recovery-cases.md`, RC1–RC7)

- **`RC3` (Prompt overflow during stall recovery — directly applicable):**
  *Current package checks (pending implementation):* pure `assemble` with exact
  65535/65536/65537 bounds (including redacted `previous_attempt=N` suffix,
  proved in `Codexturn.lean`), zero launches on local overflow vs one launch on
  synthetic provider rejection, independent cause vs uncertainty, no prompt
  sentinel leakage, distinct `step_limit`, and silence-until-deadline testing
  (existing `agentpolicy` checks such as `worker_oversized_prompt_does_not_reserve`,
  `codex_denied_calls_do_not_launch`, and `worker_sentinel_not_disclosed_on_failure`
  do not cover the two CLI consumers). *Pending downstream consumer tests:*
  explicit smaller-input retries, heartbeat-only recovery, restart with depleted
  allowance (`runstate`/`runhost`), and duplicate/reverse-order receipt replay
  (`agentusage`).
- **`RC5` (Deadline after a partial write — local single-attempt boundary):**
  *Current package checks (pending implementation):* single outer monotonic
  deadline with subtraction guards, cancellation/revocation/expiry racing,
  blocked pipes and ignored `TERM`, post-send ACK+EOF/loss producing `ambiguous`
  without retry or Claude substitution, and physical join before storage release.
  *Pending downstream consumer tests:* crash between write and receipt, wall-clock
  expiry across restart/host sleep, retry-delay waits, and durable reconciliation.
- **`RC1`, `RC2`, `RC4`, `RC6`, `RC7`:** Owned by durable `runstore`/`catalog`/
  `runstate`/`runhost` and service stages outside this local runner; `codexturn`
  contributes only strict `.Approved` boolean validation (`RC7` output boundary)
  and single-use ticket/grant consumption (`RC6` attempt boundary).

## P6 service and plugin gates (`docs/migration/service.md` and `service.tsv`)

- **`impl-plans/active/p6-plugin-host-catalog.md:325` (`dispatch`, later
  reconciled at `:1221` confirming underlying gaps remain open):** Historical
  `agent host close failed` omitted the underlying close outcome. `design.md`
  and `Codexturn.lean` (`close_alone_maps_cleanup_failed`) retain primary and
  close errors independently and refuse publication on close failure. *Pending
  in this package:* offline CLI fixtures for cleanup failure after good text and
  simultaneous primary+close faults; *pending downstream:* durable restart
  reconciliation.
- **`impl-plans/active/p6-plugin-host-catalog.md:721–722` (`provider`):** Line
  721 records synthetic loopback tests for decisions/pricing/generation/transcription
  while line 722 leaves live pricing/POST coverage open; all remain outside this
  offline local Codex stage.
- **`impl-plans/active/p6-plugin-host-catalog.md:1162` (`dispatch`, later
  corrected by `:1171` Array Gather durable recovery and `:1221` reconciliation)
  and `impl-plans/active/p6-server-http-graphql.md:903` (`dispatch`, later
  corrected by `:905` owned Work ingress and `:969` citation corrections):**
  Local package and CLI fanout/gather checks here cannot close P6. GraphQL
  parity, competing claims, late publication after restart, mixed external
  fanout recovery, credential renewal, and connector gates stay **open**
  downstream.
