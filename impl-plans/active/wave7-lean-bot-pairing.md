# Wave 7 Child Plan: Lean 4 Specification for BotPairingAuth

> Historical Wave 7 planning record. The [D25 execution schedule](../SCHEDULE.md#d25-scope-and-merge-gate) controls current work and acceptance. Do not dispatch superseded scope from this record.

**Plan ID**: `wave7-lean-bot-pairing`
**Status**: In Progress
**Wave**: 1 (parallel, no dependencies)
**Design References**: `design-docs/specs/design-server-cli-bots-ask.md` (§2.2, §7, §9 `BotPairingAuth.lean`, §11 `U-P6-02`/`U-P7-08`/`U-P7-11`/`U-P7-12`), `design-docs/specs/decisions.md` (D17, D21)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Author one complete, sorry-free, warning-free Lean 4.36.0 specification and proof module:
1. `formal/NokoSpec/Services/BotPairingAuth.lean` (namespace `NokoSpec.Services.BotPairingAuth`)

This module formally proves all pairing address hardening (`U-P6-02`), resilient per-peer failure lockout without cross-client slot burn (`W7-DES-05`), shared `GrantActivation` (`provisional | active | revoked`) usability gate across all readers, Three-Phase commit with pre-/post-rename failure boundaries, audit rotation preservation of unresolved records, Uncertainty-Over-Commit Startup Reconciliation (`W7-DES-05`), total anti-re-forwarding for paired callers and multi-shape positive peer identity verification (`W7-DES-06`), 5-lane bot board partition and strict total order, single-resolution permission requests, and idempotent read-only `look-around` bot jobs.

The module MUST be standalone over Lean core/`Std` and `NokoSpec.Common.*` (NO cross-`NokoSpec.Services.*` imports) so Wave 1 typechecks cleanly via `lake env lean -DwarningAsError=true`.

### Existing Code Patterns to Imitate (Read-Only)
- `formal/NokoSpec/Common/{AssocMap,ListLemmas,Rel}.lean`
- `formal/NokoSpec/Core/SessionStore.lean` and `formal/NokoSpec/Core/DistributedLeaseFence.lean` (for durable commit state machines and transition proofs under Lean 4.36.0 `-DwarningAsError=true`).

### Explicit Non-Goals & Forbidden Changes
- Do NOT edit `formal/NokoSpec/Services.lean`, `formal/NokoSpec.lean`, `formal/lakefile.toml`, `formal/NokoSpec/Common/*`, `design-docs/`, `src/`, `Cargo.toml`, or any sibling file.
- Do NOT run `lake build` in Wave 1 (use `lake env lean -DwarningAsError=true` only).
- Zero `sorry`, zero `admit` (and NEVER name any function or constructor `admit`), zero vacuous theorems, zero warnings under `-DwarningAsError=true`.
- Write in English with zero emojis. Do NOT run git commands.

---

## Deliverables and Exact Theorem Contracts

### Deliverable: `formal/NokoSpec/Services/BotPairingAuth.lean`
- **Namespace**: `NokoSpec.Services.BotPairingAuth`
- **Core Executable Definitions**:
  - **Hardened Pairing Address Validator (`U-P6-02`)**: `Scheme` (`http | https | other`), `HostKind` (`localhost | subdomainLocalhost | wildcard | ipv4 (a b c d : Nat) | ipv6Loopback | ipv6Unspecified | ipv6LinkLocal | ipv6Multicast | ipv6Ula | ipv6MappedV4 (a b c d : Nat) | ipv6Global | dnsName`), `validatePairingAddress (scheme : Scheme) (host : HostKind) : Bool` rejecting `localhost`, `subdomainLocalhost`, `wildcard`, `0/8`, `127/8`, `169.254/16`, `224/4`, `240/4`, `::`, `::1`, `fe80::/10`, `ff00::/8`, and mapped IPv4 equivalents; permitting `http` ONLY for canonical private literals (`10/8`, `172.16/12`, `192.168/16`, `100.64/10`, `fc00::/7`, and mapped private IPv4).
  - **Resilient Per-Peer Lockout & Three-Phase Provisional-Activation Commit (`W7-DES-05`)**:
    - `PeerBucketTable` (`AssocMap.Map String Nat` mapping peer bucket -> failed attempts, max 5 before peer lockout), `PairingCodeSlot` (`codeId`, `secretDigest`, `expiresAt`, `usedAt : Option Nat`).
    - `GrantActivation` (`provisional | active | revoked`), `GrantRecord` (`grantId`, `intentId`, `activation : GrantActivation`), `isGrantUsable (g : GrantRecord) : Bool` (`g.activation == .active`).
    - `AuditKind` (`redeemIntent | redeemCommitted | redeemAborted | redeemRolledBack | redeemUncertain`), `AuditEntry` (`intentId`, `grantId`, `kind : AuditKind`).
    - `RedeemFailureBoundary` (`none | auditIntentFail | preRenameFail | postRenameDirSyncFail | commitAuditFail | activatePreRenameFail | activateDirSyncFail`), `PairingStoreState` (`slot`, `peers`, `grants`, `audit`), `redeemCode (st : PairingStoreState) (peer : String) (now : Nat) (clientNameValid secretLeakFree secretMatches : Bool) (failure : RedeemFailureBoundary) (rollbackFails : Bool) : PairingStoreState × Bool` (returning `(nextState, tokenDelivered)`).
    - `isUnresolvedEntry (grants : List GrantRecord) (audit : List AuditEntry) (e : AuditEntry) : Bool`, `rotateAuditLog (grants : List GrantRecord) (audit : List AuditEntry) : List AuditEntry` (carrying forward all unresolved records before swap).
    - `reconcileStartup (st : PairingStoreState) : PairingStoreState` implementing strict **Uncertainty-Over-Commit Precedence** (Rule 1: any `redeemUncertain` for `intentId` revokes its grant even if `redeemCommitted` is also present, emitting `redeemRolledBack`; Rule 2: any remaining `provisional` grant is revoked with `redeemRolledBack`; Rule 3: absent grant with `redeemIntent` emits `redeemAborted`; Rule 4: `active` grant with `redeemCommitted` and zero `redeemUncertain` remains active).
  - **Remote Routing & Multi-Shape Positive Peer Identity (`W7-DES-06`)**:
    - `CallerKind` (`localOwner | pairedGrant`), `RouteTarget` (`local | remote String | allRemotes | denied`), `routeSelector (caller : CallerKind) (sel : Option String) (allFlag : Bool) : RouteTarget`.
    - `IdentitySignal` (`envelopeHeader String | extensionsOrigin String | payloadOrigin String`), `ReceivedIdentityEvidence` (`signals : List IdentitySignal`, `hasMalformedOrigin : Bool`), `verifyRemoteOrigin (expectedServerId : String) (ev : ReceivedIdentityEvidence) : Bool` (true iff `!ev.hasMalformedOrigin`, `ev.signals ≠ []`, and every signal has non-empty ID equal to `expectedServerId`), plus `handleRemoteResponse` verifying zero data returned and zero `lastSeenAt`/`lastKnown` mutation when `verifyRemoteOrigin = false`.
  - **Bot Board, Permission Requests & Bot Jobs**:
    - `BoardGroup` (5 lanes: `needsYou | inProgress | waiting | planned | closed`), `classifySessionItem`, `classifyTaskItem`, `BoardItem` (`pinned : Bool`, `rank : Nat`, `id : Nat`), `itemLt`.
    - `PermRequestState` (`pending | resolved | expired`), `answerPermRequest` (single-resolution, unexpired).
    - `BotJobLedger` (recorded period keys), `decideBotJob` (idempotent on existing key), `validateLookAroundReadOnly` (rejects writable/mutating policy).
- **Mandatory Substantive Theorems**:
  1. `pairingAddress_hardened`: accepted address is never `localhost`, `subdomainLocalhost`, `wildcard`, `0/8`, `127/8`, `169.254/16`, multicast, `::`, `::1`, `fe80::/10`, or mapped equivalents; `http` is accepted iff host is canonical private literal.
  2. `peer_failure_does_not_burn_other_peer_slot`: failed attempts from peer `p1` increment only `p1`'s bucket and leave `st.slot` and unrelated peer `p2`'s bucket unchanged (so `p2` can still redeem a valid code).
  3. `invalid_client_name_preserves_slot_and_peer`: invalid or secret-leaking `clientName` does not consume `slot` or increment `peer`'s failure count.
  4. `code_single_use_and_expiry`: a code is never redeemed at/after `expiresAt`, and once `slot.usedAt.isSome`, any subsequent redemption returns `tokenDelivered = false`.
  5. `provisional_grant_unusable_all_readers`: for every `GrantRecord` with `activation = .provisional` or `.revoked`, `isGrantUsable g = false` (independent of process state).
  6. `redeem_failure_boundaries_and_reconcile_sound`: `auditIntentFail` and `preRenameFail` leave `grants` untouched; no `redeemAborted` ever coexists with a usable grant; `tokenDelivered = true` implies the issued grant is `active` AND has a durable `redeemCommitted` entry; `rotateAuditLog` preserves every unresolved entry; after `reconcileStartup`, ZERO `provisional` grants remain, EVERY grant with a `redeemUncertain` entry (even with an earlier `redeemCommitted`) is `revoked`, and EVERY remaining `active` grant has a `redeemCommitted` entry and zero `redeemUncertain` entries.
  7. `paired_selector_no_forwarding`: for `CallerKind.pairedGrant`, `none` or `some "local"` (with `allFlag = false`) routes to `.local`, and EVERY explicit non-local selector or `allFlag = true` yields `.denied`.
  8. `verifyRemoteOrigin_positive_and_fail_closed`: empty signal list (`[]`), `hasMalformedOrigin = true`, empty ID, or any mismatched signal yields `false` and `handleRemoteResponse` returns no data and preserves `lastSeenAt`/`lastKnown` unchanged.
  9. `board_itemLt_strict_order_and_pinned_first`: `itemLt` is irreflexive and transitive, and every pinned item precedes every unpinned item.
  10. `perm_single_resolution_and_job_idempotency`: resolved/expired permission request cannot resolve again; already-recorded job period key is never re-dispatched; `validateLookAroundReadOnly` rejects any writable/mutating policy.

---

## Parallel Execution and Edit Safety Protocol
- Read `design-docs/specs/design-server-cli-bots-ask.md` §2.2, §7, §9 freshly before authoring.
- Touch ONLY this plan's declared `writePaths` (`sharedPaths: []`, `artifactRoots: []`):
  - `formal/NokoSpec/Services/BotPairingAuth.lean`
  - `impl-plans/active/wave7-lean-bot-pairing.md`

---

## Verification Commands and Required Evidence

```bash
cd formal \
  && lake env lean -DwarningAsError=true NokoSpec/Services/BotPairingAuth.lean \
  && ! grep -rnE '\b(sorry|admit)\b' NokoSpec/Services/BotPairingAuth.lean
```
Expected evidence: exit status `0`, zero warnings/errors, zero `sorry`/`admit`.

---

## Completion Criteria
- [ ] `formal/NokoSpec/Services/BotPairingAuth.lean` authored with all 10 mandatory theorem families proved cleanly without `sorry` or `admit`.
- [x] Standalone Lean verification command passes with exit status `0` under `-DwarningAsError=true`.
- [x] Progress Log updated.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Ready for Wave 1 fanout execution.
**Blockers**: None.


### Session: 2026-11-28 (Partial implementation)
**Tasks Completed**: Drafted the standalone address, per-peer redemption, audit rotation and reconciliation, remote routing and identity, board, permission and job models. Added proofs for several boundary and isolation properties.
**Tasks In Progress**: Complete the full ten theorem contracts, including token delivery and audit consistency, full reconciliation membership properties, all identity rejection cases, and address exclusion cases. Extend board/task classification and permission and job policy to match the design, and review the activation-directory-sync failure model against the shared live-reader safety invariant. The code identifier is currently reused as both intent and grant identifier; model fresh unique identifiers before claiming the full commit contract.
**Verification**: Standalone Lean command and forbidden-token scan are recorded in the plan-local evidence directory. A clean typecheck does not establish the remaining contracts.
**Blockers**: None identified; implementation remains incomplete.


### Session: 2026-11-28 (Implementation continuation 1)
**Tasks Completed**: Allocated monotonic intent and grant identifiers, retained committed evidence for live grants during rotation, and rejected malformed IPv4 octets. Proved allocation freshness under a stated initial-state invariant, retry counter advancement, delivered-grant commit evidence, positive identity verification, startup-wide provisional and uncertainty revocation, active audit evidence, strict total board ordering, task unknown fallback, and additional address and permission cases. Added task classification and option-checked permission and read-only policy models.
**Tasks In Progress**: Prove freshness is preserved over all reachable transitions and the full same-intent no-abort/usable invariant; prove all failure-boundary and reconciliation audit-emission contracts, including the combined rotation/restart behavior. Model bounded peer-table eviction and audit retention, and complete the full session/permission/job semantics. Existing proofs do not yet establish every mandatory theorem family.
**Verification**: The standalone warning-as-error command and forbidden-token scan were rerun against the continuation source; see the plan-local continuation evidence log.
**Blockers**: None identified; implementation remains incomplete.


### Session: 2026-11-28 (Implementation continuation 2)
**Tasks Completed**: Proved identifier freshness and same-intent no-abort/usable safety are preserved by every redemption boundary from a fresh safe state. Proved post-rename and activation failure outcomes, no token delivery on failure, startup rollback and abort audit emission, and preservation of healthy active grants through rotation and startup. Added concrete positive witnesses, literal address exclusions, session projection, recorded job dispatch idempotency, and full read-only policy checks.
**Tasks In Progress**: The model still lacks bounded peer eviction and bounded resolved-audit retention. The full startup invariant relating newly emitted audit records to every active grant remains to be proved; the existing active-audit theorem refers to the input audit. These gaps prevent marking the complete theorem contract done.
**Verification**: Reran the standalone warning-as-error Lean command and forbidden-token scan; the complete log is in the plan-local continuation 2 evidence directory.
**Blockers**: None identified; implementation remains incomplete.
