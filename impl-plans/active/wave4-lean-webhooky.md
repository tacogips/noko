# Wave 4 Child Plan: Lean 4 Webhooky Security, Framing, Replay, and Stream Lifecycle Specification

**Plan ID**: `wave4-lean-webhooky`
**Status**: In Progress
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§4.2, §7.1, §7.2 item 3, §8 `W4-D21-09`), `design-docs/specs/decisions.md` (D17, D20, D21)
**Depends On**: None (Wave 1)
**Write Paths**:
- `formal/NokoSpec/Plugins/SocialWebApple/WebhookySecurity.lean`
- `impl-plans/active/wave4-lean-webhooky.md`
**Shared Paths**: None
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent & Repository Context

Implement and prove `formal/NokoSpec/Plugins/SocialWebApple/WebhookySecurity.lean` (`namespace NokoSpec.Plugins.SocialWebApple.WebhookySecurity`) under Lean 4.36.0 (`-DwarningAsError=true`, zero `sorry`, zero `admit`, zero custom axioms). This module formally verifies Webhooky's pinned per-source `SignatureProfile` injective message framing, exact verification check order without any MAC-injectivity axiom (`W4-DR-03`), `ReplayStore` preservation on verification failure at `verifyAndRecordWorkflow`, live-entry retention across the full acceptance window, cross-invocation repeat rejection, fail-closed saturation, separate `noko-events` fetched-record filtering, terminal close code `1008` handling, and bounded monotone reconnect backoff.

## Explicit Non-Goals & Forbidden Paths

- Do NOT edit `formal/NokoSpec/Plugins/SocialWebApple.lean`, `formal/NokoSpec.lean`, `formal/lakefile.toml`, or any pre-existing `formal/NokoSpec/{Common,Foundation,Protocol,Agents}*` file (Wave 2 `wave4-lean-wiring` owns umbrella/root wiring).
- Do NOT create `formal/NokoSpec/Plugins.lean` (owned by Wave 3).
- Do NOT run `lake build` in this Wave 1 parallel plan; verify read-only into the repository using a `mktemp -d` `LEAN_PATH` build of `NokoSpec.Common.AssocMap`.
- **CRITICAL (`W4-DR-03`)**: Do NOT add MAC injectivity as a custom `axiom`! `verify_check_order_and_mac_binding` MUST be proved for an arbitrary pure `macFn : String → String → String` using the exact framing, skew, and recomputed-tag-membership premises specified below.
- Do NOT conflate `ingestRelayRecord` (`noko-events` relay deduplication) with inbound `verifyAndRecordWorkflow`.
- Do NOT use `sorry`, `admit` (as tactic OR identifier name), custom `axiom`, or `@[implemented_by]`.
- Do NOT edit `src/`, `Cargo.toml`, `mise.toml`, `design-docs/specs/*`, or `p3-*.md` plans.

## Reference Patterns to Imitate

- `formal/NokoSpec/Common/AssocMap.lean:Map`, `lookup`, `insert`, `erase`, `lookup_insert_same`, `lookup_insert_other`.
- Authoritative specification: `design-docs/specs/design-plugins-social-web-apple.md` §4.2 (lines 312-329), §7.2(3) (lines 486-504).

## Exact File-Level Deliverables & Theorem Inventory

### `formal/NokoSpec/Plugins/SocialWebApple/WebhookySecurity.lean`
- **Namespace**: `NokoSpec.Plugins.SocialWebApple.WebhookySecurity`
- **Imports**: `NokoSpec.Common.AssocMap`
- **Core Computable Model**:
  1. **Injective Per-Source Framing & Verifier-Derived Replay Identity**:
     - `inductive SignatureProfile | svixV1 | timestampBodyV1 deriving DecidableEq, Repr`
     - `structure SignedMessage where deliveryId : Option String; timestamp : Nat; body : String deriving DecidableEq, Repr`
     - `validDeliveryId (id : String) : Bool` (`!id.isEmpty && !id.toList.contains '.'`, or ASCII `[A-Za-z0-9_-]+` which implies non-empty and `'.' ∉ id.toList`).
     - `validFraming : SignatureProfile → SignedMessage → Bool`: `.svixV1` requires `msg.deliveryId = some id` with `validDeliveryId id = true`; `.timestampBodyV1` requires `msg.deliveryId = none`.
     - `encodeSignedMessage : SignatureProfile → SignedMessage → String`: `.svixV1` -> `(msg.deliveryId.getD "") ++ "." ++ toString msg.timestamp ++ "." ++ msg.body`; `.timestampBodyV1` -> `toString msg.timestamp ++ "." ++ msg.body`.
     - `deriveReplayId (bodyHash : String → String) (profile : SignatureProfile) (msg : SignedMessage) : String`: under `.svixV1` -> `"id:" ++ msg.deliveryId.getD ""`, under `.timestampBodyV1` -> `"hash:" ++ bodyHash (encodeSignedMessage profile msg)` (derived strictly inside the verifier from authenticated fields, never passed as an independent caller argument).
  2. **Ordered HMAC Verification (`verifyHmacRequest`)**:
     - `inductive VerifyError | invalidMessageFraming | timestampOutOfSkew | invalidSignature | invalidRetention | replayDetected | replayCacheSaturated deriving DecidableEq, Repr`
     - `structure HmacVerificationInput where profile : SignatureProfile; secret : String; msg : SignedMessage; candidateSigs : List (String × String); now : Int; maxSkew : Int`
     - `withinSkew (now : Int) (ts : Nat) (maxSkew : Int) : Bool := decide (Int.natAbs (now - Int.ofNat ts) ≤ maxSkew.toNat ∧ 0 ≤ maxSkew)` (or equivalently `now - Int.ofNat ts ≤ maxSkew ∧ Int.ofNat ts - now ≤ maxSkew` — keep the integer inequality clean for `omega`!).
     - `verifyHmacRequest (macFn : String → String → String) (inp : HmacVerificationInput) : Except VerifyError Unit`:
       1. if `!validFraming inp.profile inp.msg` then `.error .invalidMessageFraming`
       2. else if `!withinSkew inp.now inp.msg.timestamp inp.maxSkew` then `.error .timestampOutOfSkew`
       3. else if `("v1", macFn inp.secret (encodeSignedMessage inp.profile inp.msg)) ∈ inp.candidateSigs` then `.ok ()`
       4. else `.error .invalidSignature`.
  3. **Shared Atomic Replay Store (`ReplayStore`, `pruneExpired`, `verifyAndRecordWorkflow`)**:
     - `structure ReplayEntry where sourceId : String; replayId : String; expiresAt : Int deriving DecidableEq, Repr`
     - `structure ReplayStore where maxCapacity : Nat; entries : List ReplayEntry deriving DecidableEq, Repr`
     - `pruneExpired (now : Int) (store : ReplayStore) : ReplayStore := { store with entries := store.entries.filter (fun e => decide (e.expiresAt ≥ now)) }` (prunes strictly expired `e.expiresAt < now`).
     - `verifyAndRecordWorkflow (macFn : String → String → String) (bodyHash : String → String) (retentionSecs : Int) (inp : HmacVerificationInput) (store : ReplayStore) (sourceId : String) : Except VerifyError ReplayStore`:
       1. Runs `verifyHmacRequest macFn inp`; on `.error e`, returns `.error e` immediately (before any prune or insert).
       2. Checks `retentionSecs ≥ 2 * inp.maxSkew` (else `.error .invalidRetention`).
       3. Derives `rid := deriveReplayId bodyHash inp.profile inp.msg`.
       4. Computes `live := pruneExpired inp.now store`.
       5. If `live.entries.any (fun e => e.sourceId == sourceId && e.replayId == rid)` returns `.error .replayDetected`.
       6. If `live.entries.length ≥ live.maxCapacity` returns `.error .replayCacheSaturated` (without evicting live entries).
       7. Returns `.ok { live with entries := { sourceId := sourceId, replayId := rid, expiresAt := inp.now + retentionSecs } :: live.entries }`.
     - Optional state-transition wrapper `stepVerifyAndRecord ... : Except VerifyError Unit × ReplayStore` returning `(.ok (), store')` on `.ok store'` and `(.error e, store)` on `.error e` so `ReplayStore` preservation is stated directly on the returned store as well.
  4. **Separate Relay Ingestion & Stream Lifecycle**:
     - `structure RelayRecord where t : Int; fetched : Bool; payloadHash : String`
     - `structure SourceConfig where sourceId : String; includeFetched : Bool`
     - `inductive RelayIngestResult | accepted (dedupeKey : String) | droppedFetched` and `ingestRelayRecord`.
     - `inductive CloseOutcome | policyRevoked1008 | normalClose1000 | goingAway1001 | transportError | malformedFrame | canceled`
     - `inductive StreamAction | stopTerminal | stopClean | reconnect`
     - `isTerminal : CloseOutcome → Bool`, `streamNextAction (outcome : CloseOutcome) (reconnectEnabled : Bool) : StreamAction`, `reconnectBackoff (attempt initialMs maxMs : Nat) : Nat := min (initialMs * 2 ^ min (attempt - 1) 20) maxMs`.
- **Required Substantive Theorems (exact names)**:
  1. `encode_signed_message_injective`: For any `profile : SignatureProfile` and `m1 m2 : SignedMessage` with `validFraming profile m1 = true` and `validFraming profile m2 = true`, `encodeSignedMessage profile m1 = encodeSignedMessage profile m2 → m1 = m2`.
  2. `verify_check_order_and_mac_binding` AND `verify_failure_preserves_replay_store`:
     - `verifyHmacRequest macFn inp = .ok () ↔ validFraming inp.profile inp.msg = true ∧ withinSkew inp.now inp.msg.timestamp inp.maxSkew = true ∧ ("v1", macFn inp.secret (encodeSignedMessage inp.profile inp.msg)) ∈ inp.candidateSigs`.
     - Separate exact failure-order clauses (for arbitrary `macFn`, zero MAC-injectivity axiom):
       - (a) `validFraming inp.profile inp.msg = false → verifyHmacRequest macFn inp = .error .invalidMessageFraming`;
       - (b) `validFraming inp.profile inp.msg = true → withinSkew inp.now inp.msg.timestamp inp.maxSkew = false → verifyHmacRequest macFn inp = .error .timestampOutOfSkew`;
       - (c) `validFraming inp.profile inp.msg = true → withinSkew inp.now inp.msg.timestamp inp.maxSkew = true → ("v1", macFn inp.secret (encodeSignedMessage inp.profile inp.msg)) ∉ inp.candidateSigs → verifyHmacRequest macFn inp = .error .invalidSignature`.
     - `verify_failure_preserves_replay_store`: Whenever `verifyHmacRequest macFn inp = .error e`, `verifyAndRecordWorkflow macFn bodyHash retentionSecs inp store sourceId = .error e` AND `(stepVerifyAndRecord macFn bodyHash retentionSecs inp store sourceId) = (.error e, store)` (store completely unchanged, no prune or insert).
  3. `prune_never_drops_unexpired`: `∀ e ∈ store.entries, e.expiresAt ≥ now → e ∈ (pruneExpired now store).entries`.
  4. `workflow_verify_rejects_repeat_within_window`: If `verifyAndRecordWorkflow macFn bodyHash retentionSecs inp store sourceId = .ok store'`, then for ANY subsequent `inp'` sharing the same `(profile, msg)` at time `now'` with `inp.now ≤ now' ≤ inp.now + retentionSecs`, `verifyHmacRequest macFn inp' = .ok ()`, and `retentionSecs ≥ 2 * inp'.maxSkew`, `verifyAndRecordWorkflow macFn bodyHash retentionSecs inp' store' sourceId = .error .replayDetected` (and `deriveReplayId bodyHash inp'.profile inp'.msg = deriveReplayId bodyHash inp.profile inp.msg`).
  5. `workflow_verify_fails_closed_when_saturated`: When `verifyHmacRequest macFn inp = .ok ()`, `retentionSecs ≥ 2 * inp.maxSkew`, every `e ∈ store.entries` has `e.expiresAt ≥ inp.now`, `store.entries.length ≥ store.maxCapacity`, and `(sourceId, deriveReplayId bodyHash inp.profile inp.msg)` is absent from `store.entries`, `verifyAndRecordWorkflow` returns `.error .replayCacheSaturated` (and `stepVerifyAndRecord` returns `(.error .replayCacheSaturated, store)` evicting zero live entries).
  6. `fetched_record_dropped_unless_included`: `record.fetched = true → cfg.includeFetched = false → ingestRelayRecord cfg record = .droppedFetched`.
  7. `close_1008_always_terminal` and `normal_close_no_reconnect_stops_cleanly`: `isTerminal .policyRevoked1008 = true`, `streamNextAction .policyRevoked1008 true = .stopTerminal`; `streamNextAction .normalClose1000 false = .stopClean` and `streamNextAction .goingAway1001 false = .stopClean`.
  8. `backoff_bounded_and_monotone`: `reconnectBackoff attempt initialMs maxMs ≤ maxMs` and `a1 ≤ a2 → reconnectBackoff a1 initialMs maxMs ≤ reconnectBackoff a2 initialMs maxMs`.
- **Executable Sanity Checks (`#guard`)**: Include `#guard` checks for `SvixV1` vs `TimestampBodyV1` framing rejection, check order (invalid framing beats skew; skew beats MAC), duplicate replay rejection, saturation fail-closed, close `1008` terminal, and backoff cap.

## Key Pitfalls & Edge Cases

- **Proving `encode_signed_message_injective` cleanly**: Proving injectivity of `Nat.repr` (decimal digit string representation of `Nat` has no `'.'` and is injective: `toString n1 = toString n2 → n1 = n2`) is straightforward by writing a tiny helper `natDigits : Nat → List Char` (or proving `List.append` split-on-first-dot injectivity when left operand contains no `'.'`, plus `Nat.toDigits 10` injectivity via parsing back `parseDigits (natToDec n) = some n`!). Defining `encodeNat (n : Nat) : String` with an explicit left inverse `decodeNat` makes BOTH dot-freedom and injectivity 10-line structural proofs with zero brittle `String.toList` internals!
- **Never assume `macFn` injectivity**: Keep `macFn : String → String → String` unconstrained and prove `verify_check_order_and_mac_binding` directly from the `if/else` structure of `verifyHmacRequest`.
- Never name any symbol `admit`. Ensure zero warnings under `-DwarningAsError=true`.

## Edit Safety & Drift Protocol

- Read `formal/NokoSpec/Common/AssocMap.lean` fresh before writing.
- Modify ONLY the two declared `writePaths`; update only this plan's Progress Log after verification passes.

## Tasks

### TASK-001: Implement and Prove `formal/NokoSpec/Plugins/SocialWebApple/WebhookySecurity.lean`
**Status**: Completed
**Parallelizable**: Yes
**Deliverables**: `formal/NokoSpec/Plugins/SocialWebApple/WebhookySecurity.lean`

## Completion Criteria

- [x] `formal/NokoSpec/Plugins/SocialWebApple/WebhookySecurity.lean` implements all models and proves all 10 named theorems (items 1-8, including `verify_failure_preserves_replay_store` and both theorems in item 7) plus `#guard` checks.
- [x] Read-only standalone Lean check under `-DwarningAsError=true` exits 0 with zero warnings.
- [x] Zero `sorry`, zero `admit` (tactic or identifier), zero custom `axiom`, zero `implemented_by`.
- [x] Only declared `writePaths` were created/modified; Progress Log below is updated.

## Verification Commands & Required Evidence

Run in foreground from `/Users/taco/gits/tacogips/noko-wave4` (writes zero files inside the repo):
```bash
tmp=$(mktemp -d) && trap 'rm -rf "$tmp"' EXIT && mkdir -p "$tmp/NokoSpec/Common" && \
  lean -o "$tmp/NokoSpec/Common/AssocMap.olean" formal/NokoSpec/Common/AssocMap.lean && \
  LEAN_PATH="$tmp" lean -DwarningAsError=true formal/NokoSpec/Plugins/SocialWebApple/WebhookySecurity.lean
! grep -rnE '\b(sorry|admit)\b|^\s*axiom\b|implemented_by' formal/NokoSpec/Plugins/SocialWebApple/WebhookySecurity.lean
```
Expected evidence: both commands exit 0 with zero warnings and zero prohibited-construct matches.

## Progress Log

### Session: 2026-11-28 (Step 4 Plan Authoring)
**Tasks Completed**: Child plan specification authored.
**Notes**: Ready for Wave 1 parallel execution.

### Session: 2026-11-28 (Step 6 Implementation)
**Tasks Completed**: Core framing, verification, replay, relay and stream models; verification-order, store-preservation, pruning, relay, lifecycle and backoff proofs; executable checks.
**Notes**: All ten named theorems and executable checks are implemented. The standalone warning-as-error check and prohibited-construct scan pass. Formal review and downstream umbrella wiring remain with later workflow steps.
