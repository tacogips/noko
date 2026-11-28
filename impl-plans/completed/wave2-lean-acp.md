# Wave 2 Child Plan: Lean 4 ACP Wire & State Machine Specifications

**Plan ID**: `wave2-lean-acp`
**Status**: Completed
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§2, §7.1, §7.2 items 1-2), `design-docs/specs/decisions.md` (D15, D17, D19, D21)
**Depends On**: None (Wave 1)
**Write Paths**:
- `formal/NokoSpec/Protocol/AcpWire.lean`
- `formal/NokoSpec/Protocol/AcpStateMachine.lean`
- `impl-plans/active/wave2-lean-acp.md`
**Shared Paths**: None
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent & Repository Context

Implement and prove two substantive, warning-clean, sorry-free Lean 4.36.0 formal specification modules for `noko-acp` under `formal/NokoSpec/Protocol/`:

1. `formal/NokoSpec/Protocol/AcpWire.lean` (`namespace NokoSpec.Protocol.AcpWire`) — NDJSON bounded line framing, JSON-RPC 2.0 dialects (`acp`, `codexAppServer`), disjoint `RequestId` namespaces, 6-step `parseMessage` classification, unaddressed error drop, canonical encode/parse round-trip, and three-state `Patch` + metadata key-delete frame laws.
2. `formal/NokoSpec/Protocol/AcpStateMachine.lean` (`namespace NokoSpec.Protocol.AcpStateMachine`) — dual-stack server negotiation gate (`uninitialized | initialized v | locked v`), outgoing ID uniqueness and at-most-once response emission, v2 atomic `SubmitPrompt` vs cancellation race (before vs after insertion), FIFO held prompts + idle boundary, `idempotencyKey` deduplication, `V2TurnTracker`, tool-call monotonicity and turn-end settlement, and permission round-trip safety.

## Explicit Non-Goals & Forbidden Paths

- Do NOT edit `formal/NokoSpec/Protocol.lean`, `formal/NokoSpec.lean`, `formal/lakefile.toml`, or `formal/NokoSpec/Common/*.lean` (Wave 2 `wave2-lean-wiring` owns umbrella/root wiring).
- Do NOT invoke `lake build` in this Wave 1 parallel plan (parallel Wave 1 Lean workers share the working tree; use read-only `LEAN_PATH=formal/.lake/build/lib/lean lean -DwarningAsError=true` to check each file without mutating `formal/.lake/`).
- Import ONLY `NokoSpec.Common.*` (`AssocMap`, `ListLemmas`, `Rel`) — do NOT cross-import `NokoSpec.Protocol.AcpWire` from `AcpStateMachine.lean` so both files verify independently read-only before Wave 2 `lake build`.
- ZERO `sorry`, ZERO `admit`, ZERO custom `axiom` declarations, ZERO warnings under `-DwarningAsError=true`, ZERO emojis.

## Reference Patterns to Imitate

- Pure Lean 4.36.0 style, namespaces, and `AssocMap`/`ListLemmas`/`Rel` usage:
  - `formal/NokoSpec/Common/AssocMap.lean` (`AssocMap.Map`, `lookup`, `insert`, `erase`, `lookup_insert_other`, `lookup_erase_same`, `lookup_erase_other`)
  - `formal/NokoSpec/Common/ListLemmas.lean` (`fold_invariant`, `bounded_length`)
  - `formal/NokoSpec/Common/Rel.lean` (`Table`, `Txn`, `error_rollback`)
  - `formal/NokoSpec/Common/WriteRetry.lean`, `formal/NokoSpec/Common/GoogleTokenSource.lean`
- Authoritative protocol semantics: `design-docs/specs/design-aiagents-acp.md` §2.1-§2.5, §7.2 (1)-(2).

## Exact File-Level Deliverables & Theorem Inventory

### 1. `formal/NokoSpec/Protocol/AcpWire.lean` (`namespace NokoSpec.Protocol.AcpWire`)
- **Imports**: `NokoSpec.Common.AssocMap`, `NokoSpec.Common.ListLemmas`.
- **Core Model**:
  - `Dialect` (`acp | codexAppServer`), `RequestId` (`int (n : Int) | str (s : String)`), `ErrorCode` (standard constants `-32700`, `-32600`, `-32601`, `-32602`, `-32603`, `-32000`, `-32002`, `-32022`, `-32800`), `Patch (α : Type)` (`unchanged | clear | set (v : α)`).
  - `RawJson` (structured JSON AST modeling syntax error, array/batch, non-object scalar, and object fields including `jsonrpc`, `method`, `params`, `id` with explicit `null`/invalid/valid distinction, `error`, `result`), `WireMessage` (`request | notification | response`), `ParseOutcome` (`ok (msg : WireMessage) | dropUnaddressedError | replyError (id : Option RequestId) (code : Int)`).
  - `encodeMessage : Dialect → WireMessage → RawJson` and `parseMessage : Dialect → RawJson → ParseOutcome`.
  - `applyPatch : Option α → Patch α → Option α` and `applyMetadata : AssocMap.Map String α → Patch (AssocMap.Map String (Option α)) → AssocMap.Map String α` (null entry deletes key, `some v` sets key, unrelated keys preserved).
  - `LineFrameState` (`maxFrameBytes : Nat`, `buf : List UInt8`) with `feed` and `flush` splitting on `0x0A`, dropping empty lines, and failing closed when frame length exceeds `maxFrameBytes`.
- **Required Substantive Theorems (exact names)**:
  1. `id_namespace_disjoint`: `∀ (n : Int) (s : String), RequestId.int n ≠ RequestId.str s`.
  2. `batch_rejected`: any JSON array root yields `ParseOutcome.replyError none (-32600)`.
  3. `strict_version_required`: under `Dialect.acp`, an object with missing or `≠ "2.0"` `"jsonrpc"` yields `ParseOutcome.replyError none (-32600)`.
  4. `null_id_request_not_notification`: an object with `"method"` and explicit `"id": null` yields `ParseOutcome.replyError none (-32600)` (and never `ParseOutcome.ok (.notification ..)`).
  5. `unaddressed_error_dropped`: an object without `"method"`, non-null `"error"`, and absent or `null` `"id"` yields `ParseOutcome.dropUnaddressedError`.
  6. `params_error_preserves_valid_id`: an object with valid `"method"`, valid `id`, and invalid scalar/bool `"params"` yields `ParseOutcome.replyError (some id) (-32600)`.
  7. `encode_parse_roundtrip`: for any well-formed `WireMessage` under `d : Dialect`, `parseMessage d (encodeMessage d msg) = .ok msg`.
  8. `patch_apply_laws` and `metadata_patch_delete_frame`: `unchanged` preserves, `clear` empties, `set` replaces; applying a metadata key deletion (`none`) removes the target key while preserving every distinct key `k' ≠ k`.
  9. `line_frame_no_empty_no_lf` and `line_frame_bound`: every frame emitted by `feed`/`flush` is non-empty (`frame.length > 0`), contains no `0x0A`, and satisfies `frame.length ≤ st.maxFrameBytes`.

### 2. `formal/NokoSpec/Protocol/AcpStateMachine.lean` (`namespace NokoSpec.Protocol.AcpStateMachine`)
- **Imports**: `NokoSpec.Common.AssocMap`, `NokoSpec.Common.ListLemmas`, `NokoSpec.Common.Rel`.
- **Core Model**:
  - `NegotiationPhase` (`uninitialized | initialized (v : Nat) | locked (v : Nat)`), `selectVersion (hosted : List Nat) (requested : Nat) : Option Nat`, `handleServerRequest`.
  - `ConnState` (`nextId : Nat`, `pending`, `inFlight`, `closed`), outgoing ID allocation (`allocId`), `cancelInFlight` (`$/cancel_request` signaling without overriding a settled outcome), `emitOnce` (removing `inFlight` entry so late cancellation or duplicate completion emits zero additional responses).
  - `V2SessionState` (`idle | running | closed | deleted`), FIFO `heldPrompts`, `idempotency` map (`AssocMap`), `V2PromptRaceOutcome` (`inserted (msgId : Nat) | cancelled (-32800)`), atomic `submitPrompt`, `cancelBeforeInsert`, `cancelAfterInsert`, `handleSessionCancel`.
  - `V2TurnTracker` (`accepted : Bool`, `sawActive : Bool`, `finalIdle : Option String`), `stepTracker`, `isFinished`.
  - `ToolCallStatus` + `ToolCallRank` (`pending => 0`, `inProgress | paused => 1`, `completed | failed | cancelled => 2`), monotonic `advanceToolCall`, `settleOpenToolCalls`.
  - `PermissionCheck` (`offered : List String`, `selected : Option String`, `isCancelled : Bool`), `validatePermissionChoice`.
- **Required Substantive Theorems (exact names)**:
  1. `pre_init_rejects_non_init_requests` and `pre_init_ignores_notifications`.
  2. `select_version_is_highest_compatible`: `selectVersion hosted req = some v → v ∈ hosted ∧ v ≤ req ∧ (∀ u ∈ hosted, u ≤ req → u ≤ v)` plus `selectVersion hosted req = none ↔ ∀ u ∈ hosted, ¬ (u ≤ req)`.
  3. `post_lock_rejects_repeat_init`: in `locked v`, `initialize` returns `-32600` and phase stays `locked v`.
  4. `unique_outgoing_ids` and `at_most_once_response`: consecutive outgoing IDs are strictly increasing/distinct; after first response emission removes the `inFlight` entry, any second completion or late `$/cancel_request` emits zero responses.
  5. `cancel_before_insertion_yields_cancelled_no_insert`: cancellation winning while a held prompt is queued removes it without insertion and emits `-32800` once.
  6. `cancel_after_insertion_yields_original_message_id_once`: cancellation arriving after atomic insertion emits the original `messageId` once (never `-32800`, never twice).
  7. `v2_idle_boundary_and_fifo_held`: held prompts are never inserted while `running`; `session/cancel` rejects all prior held prompts with `-32800`.
  8. `v2_idempotency_no_duplicate_insert`: repeating an already-inserted `idempotencyKey` returns its original `messageId` without mutating session/queue state.
  9. `v2_tracker_ignores_stale_idle` and `v2_tracker_finishes_iff_both_halves`: stale `idle` when `!accepted ∧ !sawActive` is ignored; `isFinished t = true ↔ t.accepted = true ∧ t.finalIdle.isSome`.
  10. `tool_call_status_monotonic` and `turn_end_settles_all_open`: valid transitions never decrease rank and ignore updates after rank `2`; `settleOpenToolCalls` leaves every open tool call at rank `2`.
  11. `permission_never_selects_unoffered` and `permission_cancelled_always_cancels`.

## Critical Pitfalls to Avoid

- Do NOT make vacuous theorems (e.g. `True` or definitions that return constant values ignoring inputs). Every function must genuinely compute over its inputs and every theorem must prove the domain invariant.
- Lean 4.36.0 `-DwarningAsError=true` treats unused variables, unused simp args, and unreachable match arms as hard errors. Prefix intentionally unused binders with `_` and remove redundant `simp` lemmas.
- Keep `encodeMessage`/`parseMessage` simple and structural (not string-parsing JSON) so `encode_parse_roundtrip` proves cleanly by structural induction/case analysis without `sorry`.
- Verify every proof uses only standard Lean axioms (`propext`, `Quot.sound`, `Classical.choice` or none).

## Edit Safety & Drift Protocol

- Read `formal/NokoSpec/Common/{AssocMap,ListLemmas,Rel}.lean` fresh before writing.
- Modify ONLY the three declared `writePaths`; update only this plan's Progress Log after verification succeeds.

## Tasks

### TASK-001: Implement and Prove `formal/NokoSpec/Protocol/AcpWire.lean`
**Status**: Completed
**Parallelizable**: Yes
**Deliverables**: `formal/NokoSpec/Protocol/AcpWire.lean`

### TASK-002: Implement and Prove `formal/NokoSpec/Protocol/AcpStateMachine.lean`
**Status**: Completed
**Parallelizable**: Yes
**Deliverables**: `formal/NokoSpec/Protocol/AcpStateMachine.lean`

## Completion Criteria

- [x] `formal/NokoSpec/Protocol/AcpWire.lean` implements the wire model and proves all 11 required theorems with zero `sorry`/`admit`/`axiom`.
- [x] `formal/NokoSpec/Protocol/AcpStateMachine.lean` implements the state machine model and proves all 16 required theorems with zero `sorry`/`admit`/`axiom`.
- [x] Both files pass `LEAN_PATH=formal/.lake/build/lib/lean lean -DwarningAsError=true` with exit code 0 and zero warnings.
- [x] Only declared `writePaths` were created/modified; Progress Log below is updated.

## Verification Commands & Required Evidence

Run in foreground from `/Users/taco/gits/tacogips/noko-wave2`:
```bash
LEAN_PATH=formal/.lake/build/lib/lean lean -DwarningAsError=true formal/NokoSpec/Protocol/AcpWire.lean
LEAN_PATH=formal/.lake/build/lib/lean lean -DwarningAsError=true formal/NokoSpec/Protocol/AcpStateMachine.lean
! grep -rnE '\b(sorry|admit)\b|^\s*axiom\b' formal/NokoSpec/Protocol/AcpWire.lean formal/NokoSpec/Protocol/AcpStateMachine.lean
```
Expected evidence: all three commands exit 0 with zero warnings and zero placeholder matches.

## Progress Log

### Session: 2026-11-28 (Step 4 Plan Authoring)
**Tasks Completed**: Plan specification created.
**Notes**: Ready for Wave 1 parallel execution.

### Session: 2026-11-28 (Step 6 Implementation)
**Tasks Completed**: TASK-001 and TASK-002 implemented and independently checked.
**Notes**: Both Lean commands passed with warnings treated as errors; the placeholder and custom axiom scan passed. Formal review and downstream umbrella wiring remain pending. The state-machine theorem count above was corrected to 16.

### Session: 2026-11-28 (Step 7 Review Revision)
**Tasks Completed**: Addressed W2-ACP-WIRE-001 by aligning `authRequired` (-32000) and `unsupportedVersion` (-32022) with the design error registry.
**Verification**: Both plan-declared Lean commands and the placeholder/axiom scan exited 0 with no warnings or matches. Direct Lean assertions for both mappings also passed. Fresh logs are in `tmp/plan-wave-2-acp-tool-kit-aiagents/wave2-lean-acp/revision-verify-*.log`.
