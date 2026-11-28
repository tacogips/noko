# Wave 3 Lean 4 Specification: Gmail Tier and Google OAuth Scope

**Plan ID**: `w3-lean-google-gmail-oauth`
**Status**: Completed
**Wave**: 1 (Parallelizable; zero dependencies)
**Design Reference**: `design-docs/specs/design-plugins-google-productivity.md#31-gmail-cratespluginsgmail`, `#5-upstream-defect-remediation-ledger-d21`, `#6-lean-4-formal-specifications-formalnokospecplugins`
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## 1. Intent, Context, and Scope

Author complete, warning-free, zero-`sorry`, zero-`admit` Lean 4.36.0 formal specifications and machine-checked proofs for:

1. `formal/NokoSpec/Plugins/Google/GmailTier.lean` (`NokoSpec.Plugins.Google.GmailTier`): Gmail 5-mode compile-time tier isolation, GraphQL preflight precedence, positive-evidence disjoint mutation write-retry (`D21-01`), and idempotent token-file journal recovery.
2. `formal/NokoSpec/Plugins/Google/GoogleOAuthScope.lean` (`NokoSpec.Plugins.Google.GoogleOAuthScope`): 10-product least-privilege reader OAuth scopes, Marketing `--product` role gating, 5-source external credential mutual exclusion & per-profile shadowing composed with `Common.GoogleTokenSource`, normalized profile collision rejection (`D21-03`), and `gcloud` revoke/`invalid_rapt` non-retry policy (`D21-08`).

### Scope and Write Ownership

- **Write Paths**: `formal/NokoSpec/Plugins/Google/GmailTier.lean`, `formal/NokoSpec/Plugins/Google/GoogleOAuthScope.lean`, `impl-plans/active/w3-lean-google-gmail-oauth.md`
- **Shared Paths**: None (do NOT edit `formal/NokoSpec/Plugins/Google.lean`, `formal/NokoSpec/Plugins.lean`, or `formal/NokoSpec.lean`; Wave 2 `w3-lean-productivity-ocr-yt-hubs` wires those imports).
- **Non-Goals / Forbidden Changes**:
  - Do NOT edit `src/`, `Cargo.toml`, `mise.toml`, `AGENTS.md`, `CLAUDE.md`, `design-docs/`, `formal/NokoSpec/Common/*`, `formal/NokoSpec/Foundation/*`, or any gated `p3-plugin-*.md` plan.
  - Do NOT run `lake build` concurrently in Wave 1 (use read-only `lake env lean -DwarningAsError=true`).
  - Do NOT use `sorry`, `admit` (avoid naming ANY function/constructor `admit` so `\b(sorry|admit)\b` stays clean), custom `axiom`, `@[implemented_by]`, opaque `Float`, or Mathlib imports.

### Existing Patterns to Imitate

- `formal/NokoSpec/Foundation/Httpx.lean:45-51` (`Failure` with `status : Option Int`), `:82-97` (`classify`, `Failure.notDispatched`, `Failure.outcome`, `writeRetryDecision`), `:160-169` (`classify_fail_closed_unknown`).
- `formal/NokoSpec/Common/WriteRetry.lean:14-31` (`decide`, `written_never_retries`, `unsafe_never_retries`).
- `formal/NokoSpec/Common/GoogleTokenSource.lean:4-34` (`Source`, `select`, `refreshDue`, `explicit_precedence`, `stored_precedence`, `revoked_excluded`, `refresh_at_expiry`).
- `formal/NokoSpec/Common/ListLemmas.lean:12` (`dedup`).

---

## 2. Target Files, Symbols, and Proof Obligations

### Deliverable 1: `formal/NokoSpec/Plugins/Google/GmailTier.lean`

- **Namespace**: `NokoSpec.Plugins.Google.GmailTier`
- **Imports**: `NokoSpec.Common.WriteRetry`, `NokoSpec.Foundation.Httpx`
- **Required Types & Functions**:
  - `inductive GmailMode | reader | draft | sender | threads | messageBox`
  - `inductive GmailOpKind | readQuery | collectDigest | draftMut | sendMut | mailboxMut | ingestMut`
  - `inductive GmailCrate | core | read | outbound | draft | send | mailbox | ingest | cli`
  - `linkedCrates : GmailMode -> List GmailCrate` (`reader => [core, read, cli]`, `draft => [core, read, outbound, draft, cli]`, `sender => [core, read, outbound, draft, send, cli]`, `threads => [core, read, mailbox, cli]`, `messageBox => [core, read, ingest, cli]`), `requiredCrate : GmailOpKind -> GmailCrate`, `modeAllows (m : GmailMode) (op : GmailOpKind) : Bool := (linkedCrates m).contains (requiredCrate op)`.
  - `inductive PreflightOutcome | ok | validationError | capabilityDenied | resourceLimit`, `PreflightOutcome.exitCode : PreflightOutcome -> Nat` (`0, 2, 5, 2`), `preflightDecision (syntaxValid : Bool) (mode : GmailMode) (rootOps : List GmailOpKind) (estimatedRequests : Nat) : PreflightOutcome` (strict precedence: `!syntaxValid -> validationError`, then any `!modeAllows mode op -> capabilityDenied`, then `estimatedRequests > 1000 -> resourceLimit`, else `ok`).
  - `inductive TransportCause | noSuchHost | dnsTemporary | connectionRefused | networkUnreachable | canceled | timeout | reset | other`; `isTerminalCause : TransportCause -> Bool` (`canceled | timeout | reset => true`, else `false`).
  - `writeFailedBeforeConnection (f : Foundation.Httpx.Failure) (cause : TransportCause) : Bool` — returns `true` iff `f.status.isNone && f.notDispatched && !isTerminalCause cause` AND `((f.stage == .dns && (cause == .noSuchHost || cause == .dnsTemporary || cause == .networkUnreachable || cause == .other)) || (f.stage == .connect && (cause == .connectionRefused || cause == .networkUnreachable)))`.
  - `inductive MutationDecision | retry | stop | outcomeUnknown`; `mutationRetryDecision (f : Foundation.Httpx.Failure) (cause : TransportCause) (isRateLimit403 : Bool) (retryAfterSec : Option Nat) (attempt maxRetries : Nat) : MutationDecision` branching disjointly first on `f.status : Option Int`:
    - `some s` (*Disjoint HTTP response branch*, independent of `f.notDispatched`): `500 ≤ s ∧ s < 600 => .outcomeUnknown`; `s == 429 || (s == 403 && isRateLimit403)` => if `retryAfterSec` is `some ra` with `ra > 60` then `.stop` else if `attempt < maxRetries` then `.retry` else `.stop`; else `.stop`.
    - `none` (*No-response transport branch*, gated on `f.notDispatched = true`): if `writeFailedBeforeConnection f cause` then (if `attempt < maxRetries` then `.retry` else `.stop`) else `.outcomeUnknown`.
  - Token-file transaction journal: `inductive TxnOp | replace | revoke`, `inductive TxnPhase | idle | staged | journaled | applied | cleaned`, `inductive TokenVal | old | new | absent`, `structure TxnState` (`op`, `phase`, `live`, `backup : Option TokenVal`), `recoverTxn : TxnState -> TxnState` (on `.idle` clears `backup := none` preserving `live`; on `.staged | .journaled` recovers to `phase := .idle, live := .old, backup := none`; on `.applied | .cleaned` recovers to `phase := .idle, backup := none` with `live := .new` for `replace` and `live := .absent` for `revoke`).
- **Required Proved Theorems**:
  1. **Tier isolation**: `reader_forbids_write_crates`, `draft_forbids_send_mailbox_ingest`, `threads_forbids_outbound_draft_send_ingest`, `messageBox_forbids_outbound_draft_send_mailbox`, and `modeAllows_iff_linked`.
  2. **Preflight precedence**: `preflight_capability_beats_budget` (unauthorized op in `rootOps` yields `.capabilityDenied` exit `5` even when `estimatedRequests > 1000`); `preflight_budget_when_authorized` (all authorized ops + `estimatedRequests > 1000` yields `.resourceLimit` exit `2`).
  3. **Mutation retry positive-evidence & disjointness soundness (`D21-01`)**:
     - `noStatus_notDispatched_false_unknown`: `f.status = none -> f.notDispatched = false -> mutationRetryDecision ... = .outcomeUnknown` (and connect to `Foundation.Httpx.classify_fail_closed_unknown` / `Common.WriteRetry`).
     - `noStatus_terminal_cause_unknown`: `f.status = none -> isTerminalCause cause = true -> mutationRetryDecision ... = .outcomeUnknown` (explicitly covering `(Stage.dns, .reset)`, `(Stage.dns, .timeout)`, `(Stage.dns, .canceled)` even when `f.notDispatched = true`).
     - `noStatus_tls_or_later_unknown`: `f.status = none -> Foundation.Httpx.Stage.tls ≤ f.stage -> mutationRetryDecision ... = .outcomeUnknown`.
     - `noStatus_allowlisted_retries_iff`: `f.status = none -> writeFailedBeforeConnection f cause = true -> (mutationRetryDecision ... = .retry ↔ attempt < maxRetries)`.
     - `http_5xx_unknown`: `f.status = some s -> 500 ≤ s -> s < 600 -> mutationRetryDecision ... = .outcomeUnknown`.
     - `http_rate_limit_retries_iff`: `f.status = some s -> (s = 429 ∨ (s = 403 ∧ isRateLimit403 = true)) -> (retryAfterSec = none ∨ ∃ ra, retryAfterSec = some ra ∧ ra ≤ 60) -> (mutationRetryDecision ... = .retry ↔ attempt < maxRetries)`.
     - `http_retryAfter_gt_60_stops`: `f.status = some s -> (s = 429 ∨ (s = 403 ∧ isRateLimit403 = true)) -> retryAfterSec = some ra -> ra > 60 -> mutationRetryDecision ... = .stop`.
     - `http_other_status_stops`: non-`5xx`, non-`429`, non-qualifying-`403` `some s` -> `.stop`.
  4. **Journal recovery**: `recoverTxn_idempotent` (`recoverTxn (recoverTxn s) = recoverTxn s`), `recoverTxn_replace_range` (`s.op = .replace -> (s.phase ≠ .idle ∨ s.live = .old ∨ s.live = .new) -> (recoverTxn s).live = .old ∨ (recoverTxn s).live = .new`), `recoverTxn_revoke_range` (`s.op = .revoke -> (s.phase ≠ .idle ∨ s.live = .old ∨ s.live = .absent) -> (recoverTxn s).live = .old ∨ (recoverTxn s).live = .absent`).

### Deliverable 2: `formal/NokoSpec/Plugins/Google/GoogleOAuthScope.lean`

- **Namespace**: `NokoSpec.Plugins.Google.GoogleOAuthScope`
- **Imports**: `NokoSpec.Common.GoogleTokenSource`, `NokoSpec.Common.ListLemmas`
- **Required Types & Functions**:
  - `inductive GoogleProduct | calendar | gmail | docs | sheets | drive | analytics | marketing | ocr | service | youtube`
  - `inductive GoogleRole | reader | draft | sender | threads | messageBox | writer | deleter | admin | auth`
  - `inductive MarketingSubProduct | googleAds | adsense | admob | analyticsData | searchConsole`
  - `inductive OAuthScope` (canonical scopes across all 10 products) + `isWriteScope : OAuthScope -> Bool`.
  - `requiredScopes (p : GoogleProduct) (r : GoogleRole) (sub : Option MarketingSubProduct) : Option (List OAuthScope)`: returns `none` whenever `p ≠ .marketing` and `sub.isSome`; for `p = .marketing` requires `some sub`, restricts `adsense`/`analyticsData`/`searchConsole` to `.reader` only and `admob` to `.reader | .writer` (rejecting `.deleter`, `.admin`).
  - `inductive ExternalSource | accessToken | tokenStoreJson | tokenStorePath | serviceAccountJson | serviceAccountPath`, `structure EnvGroup` (5 `Bool` flags), `EnvGroup.activeCount : EnvGroup -> Nat`, `selectFromGroup : EnvGroup -> Except CredErr (Option ExternalSource)`, `selectExternal (profileGroup productGroup : EnvGroup) : Except CredErr (Option ExternalSource)` (if `profileGroup.activeCount > 0` evaluate `profileGroup` only, shadowing `productGroup`).
  - Composition with `Common.GoogleTokenSource`: `resolveTokenSource (hasExternal stored legacy revoked : Bool) : Common.GoogleTokenSource.Source := Common.GoogleTokenSource.select hasExternal stored legacy revoked`, `tokenRefreshDue := Common.GoogleTokenSource.refreshDue`.
  - `profilesUnique (normalize : String -> String) (ids : List String) : Bool := (Common.ListLemmas.dedup (ids.map normalize)).length == ids.length`.
  - `inductive BootstrapOutcome | ok | authRequired (automaticRetry : Bool) | confirmRequired | otherError`; `revokeDecision (confirm : Bool) : BootstrapOutcome`; `invalidRaptDecision (oauthError oauthErrorSubtype : String) : BootstrapOutcome`.
- **Required Proved Theorems**:
  1. **Least-privilege reader scope isolation**: `reader_scopes_no_write` — for every `p ∈ [.gmail, .docs, .sheets, .drive, .calendar, .analytics, .youtube]`, `∃ scopes, requiredScopes p .reader none = some scopes ∧ ∀ sc ∈ scopes, isWriteScope sc = false`.
  2. **Marketing `--product` role gating**: `non_marketing_rejects_sub`, `marketing_readonly_subs_reject_non_reader` (`sub ∈ {adsense, analyticsData, searchConsole}`, `r ≠ .reader` -> `none`), `admob_rejects_deleter_admin`.
  3. **Credential mutual exclusion, shadowing, and expiry**: `conflicting_group_errors` (`activeCount g ≥ 2 -> ∃ e, selectFromGroup g = .error e`), `profile_group_shadows_product` (`profileGroup.activeCount > 0 -> selectExternal profileGroup productGroup = selectFromGroup profileGroup`), `revoked_legacy_never_selected` (via `Common.GoogleTokenSource.revoked_excluded`), `expired_token_refresh_due` (`expiresAt ≤ now -> tokenRefreshDue now expiresAt margin = true`).
  4. **Profile collision & `invalid_rapt`**: `profilesUnique_rejects_collision` (if `ids` contains two entries at distinct indices with the same normalized key, or `!(ids.map normalize).Nodup`, then `profilesUnique normalize ids = false`), `revoke_requires_confirm`, `invalid_rapt_auth_required_no_retry`.

---

## 3. Key Pitfalls and Edge Cases

- **`Foundation.Httpx.Failure.status` is `Option Int`**: Match `some s` with `Int` comparisons (`500 ≤ s ∧ s < 600`, `s == 429`, `s == 403`), not `Nat`.
- **Disjoint `f.status` branching**: Never require `f.notDispatched = true` on `f.status = some s` — `Failure.notDispatched` returns `false` whenever `f.status.isSome` (`Httpx.lean:91-92`), so putting `notDispatched` ahead of `some s` would break HTTP `429`/rate-limit `403` retries!
- **Clean `profilesUnique` proof**: If `List.eraseDups` length lemmas are verbose in Lean 4.36, either prove a small 8-line helper lemma `eraseDups_length_lt_of_not_nodup` / `eraseDups_length_eq_iff_nodup` or define `hasDuplicate [BEq α] : List α -> Bool` recursively so collision rejection proves in 5 lines while still referencing `Common.ListLemmas.dedup`.
- **Executable `#guard` checks** (include in both files):
  - `GmailTier`: `reader` denies `sendMut`; unauthorized op + `1500` requests -> `.capabilityDenied`; unobserved DNS fallback (`classify {observerAttached := false} none (some {isDNS := true})`) -> `.outcomeUnknown`; `(Stage.dns, .reset)` with `notDispatched = true` -> `.outcomeUnknown`; `(Stage.dns, .noSuchHost)` with `notDispatched = true`, `attempt = 0 < 3` -> `.retry`; `some 429` with `Retry-After = some 30` -> `.retry`, `some 61` -> `.stop`; `some 503` -> `.outcomeUnknown`.
  - `GoogleOAuthScope`: `requiredScopes .gmail .reader none` has no write scopes; `requiredScopes .gmail .reader (some .adsense) = none`; `requiredScopes .marketing .writer (some .adsense) = none`; `requiredScopes .marketing .admin (some .admob) = none`; conflicting `EnvGroup` errors; `invalidRaptDecision "invalid_grant" "invalid_rapt" == .authRequired false`.

---

## 4. Verification Commands and Completion Criteria

Run in foreground from workspace root (read-only against `formal/.lake`):

1. `cd formal && lake env lean -DwarningAsError=true NokoSpec/Plugins/Google/GmailTier.lean && lake env lean -DwarningAsError=true NokoSpec/Plugins/Google/GoogleOAuthScope.lean` -> exits `0` with zero warnings and zero errors.
2. `test -f formal/NokoSpec/Plugins/Google/GmailTier.lean && test -f formal/NokoSpec/Plugins/Google/GoogleOAuthScope.lean && (grep -rnE '\b(sorry|admit)\b|^\s*axiom\b|implemented_by' formal/NokoSpec/Plugins/Google/GmailTier.lean formal/NokoSpec/Plugins/Google/GoogleOAuthScope.lean; s=$?; test "$s" -eq 1)` -> exits `0` (`grep` exit status `1`, zero matches).

### Completion Criteria

- [x] `formal/NokoSpec/Plugins/Google/GmailTier.lean` implements all required models, all 4 theorem groups, and `#guard` checks
- [x] `formal/NokoSpec/Plugins/Google/GoogleOAuthScope.lean` implements all required models, all 4 theorem groups, and `#guard` checks
- [x] Both files pass `lake env lean -DwarningAsError=true` with zero warnings and pass the fail-closed forbidden-construct scan (`test "$s" -eq 1`)
- [x] Progress Log below updated by the implementing worker without modifying `NokoSpec.lean`, `Plugins.lean`, `Google.lean`, `src/`, or `Cargo.toml`

---

## 5. Progress Log

### Session: 2026-11-28 (Wave 3 Plan Creation)
**Tasks Completed**: Plan authored against accepted `design-docs/specs/design-plugins-google-productivity.md`.

### Session: 2026-11-28 (Wave 1 Implementation)
**Tasks Completed**: Implemented Gmail tier, preflight, mutation retry and journal recovery models and proofs; implemented Google OAuth scopes, credential selection, collision rejection and bootstrap models and proofs. Both scoped Lean checks and the fail-closed forbidden-construct scan passed.
**Notes**: Independent integrity and adversarial reviews and Wave 2 import wiring and full build remain downstream. Evidence is under `tmp/noko-plan-wave-3/w3-lean-google-gmail-oauth/`.

## Related Plans

- **Next**: `w3-lean-productivity-ocr-yt-hubs.md` (Wave 2 hub wiring & full `lake build` gate)
- **Governs**: `p3-plugin-gmail.md`, `p3-plugin-ganalytics-gdocs-gcal.md`, `p3-plugin-gmarketing-gservice.md`, `p3-plugin-ocr-youtube.md`
