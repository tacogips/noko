# Wave 3 Lean 4 Specification: Docs/Calendar/Analytics Mutate and Marketing/Service Policy

**Plan ID**: `w3-lean-google-docs-cal-mkt-svc`
**Status**: Completed
**Wave**: 1 (Parallelizable; zero dependencies)
**Design Reference**: `design-docs/specs/design-plugins-google-productivity.md#32-google-analytics-cratespluginsgoogle-analytics`, `#33-google-documents-docs-sheets-and-drive-cratespluginsgoogle-documents`, `#34-google-calendar-cratespluginsgoogle-calendar`, `#35-google-marketing-cratespluginsgoogle-marketing`, `#36-google-service-cratespluginsgoogle-service`, `#62-per-module-models-and-required-proved-theorems`
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## 1. Intent, Context, and Scope

Author complete, warning-free, zero-`sorry`, zero-`admit` Lean 4.36.0 formal specifications and machine-checked proofs for:

1. `formal/NokoSpec/Plugins/Google/DocsCalendarMutate.lean` (`NokoSpec.Plugins.Google.DocsCalendarMutate`): Google Documents role disjointness & Drive resumable upload `308` next-offset/stall safety (`D21-05`), Google Analytics response-completion-aware non-GET failure classification & single `401` refresh (`D21-03`), and Google Calendar method-first raw `calendarAPI` classification & disjoint positive-evidence write-retry (`D21-06`).
2. `formal/NokoSpec/Plugins/Google/MarketingServicePolicy.lean` (`NokoSpec.Plugins.Google.MarketingServicePolicy`): Google Marketing 4-tier disjoint isolation, `plan`/`validate`/`apply` gates, `500_000_000` micros cap & non-repeating multi-step manager-link state machine; Google Service 5-tier disjointness, Billing Admin single-use signed plan replay store over `Common.Rel.Table`/`Txn`, quota override check, polling deadline bound, and D21-08 `apiKeysErrorCode` fix.

### Scope and Write Ownership

- **Write Paths**: `formal/NokoSpec/Plugins/Google/DocsCalendarMutate.lean`, `formal/NokoSpec/Plugins/Google/MarketingServicePolicy.lean`, `impl-plans/active/w3-lean-google-docs-cal-mkt-svc.md`
- **Shared Paths**: None (do NOT edit `formal/NokoSpec/Plugins/Google.lean`, `formal/NokoSpec/Plugins.lean`, or `formal/NokoSpec.lean`; Wave 2 `w3-lean-productivity-ocr-yt-hubs` wires those imports).
- **Non-Goals / Forbidden Changes**:
  - Do NOT edit `src/`, `Cargo.toml`, `mise.toml`, `AGENTS.md`, `CLAUDE.md`, `design-docs/`, `formal/NokoSpec/Common/*`, `formal/NokoSpec/Foundation/*`, or any gated `p3-plugin-*.md` plan.
  - Do NOT run `lake build` concurrently in Wave 1 (use read-only `lake env lean -DwarningAsError=true`).
  - Do NOT use `sorry`, `admit` (avoid naming ANY function/constructor `admit`), custom `axiom`, `@[implemented_by]`, opaque `Float`, or Mathlib imports.

### Existing Patterns to Imitate

- `formal/NokoSpec/Foundation/Httpx.lean:45-51` (`Failure`, `status : Option Int`), `:82-97` (`classify`, `Failure.notDispatched`, `Failure.outcome`).
- `formal/NokoSpec/Common/WriteRetry.lean:14-31` (`decide`, `written_never_retries`).
- `formal/NokoSpec/Common/AssocMap.lean:10-50` (`lookup`, `insert`, `lookup_insert_same`).
- `formal/NokoSpec/Common/Rel.lean:7-59` (`Table`, `Table.lookup`, `Table.upsert`, `Txn`, `run`, `error_rollback`).

---

## 2. Target Files, Symbols, and Proof Obligations

### Deliverable 1: `formal/NokoSpec/Plugins/Google/DocsCalendarMutate.lean`

- **Namespace**: `NokoSpec.Plugins.Google.DocsCalendarMutate`
- **Imports**: `NokoSpec.Common.WriteRetry`, `NokoSpec.Foundation.Httpx`
- **Required Types & Functions**:
  - **Documents & Drive Resumable Upload (`D21-05`)**:
    - `inductive DocProduct | docs | sheets | drive`, `inductive DocRole | reader | writer`, `inductive DocCommandKind | metaCmd | readCmd | writeCmd`, `docAllows : DocRole -> DocCommandKind -> Bool`.
    - `structure UploadUrl` (`scheme : String`, `host : String`, `hasPort : Bool`, `hasUserinfo : Bool`, `hasFragment : Bool`); `validUploadUrl (u : UploadUrl) : Bool` (`https`, `www.googleapis.com` or `upload.googleapis.com`, no port/userinfo/fragment).
    - `structure UploadState` (`offset total stalledCount : Nat`); `inductive RangeHeader | absent | present (lastByte : Nat) | malformed`; `inductive ChunkResponse | http2xx | http308 (location : Option UploadUrl) (range : RangeHeader) | http3xxOther | http4xx | http5xx | transportFailed (notDispatched : Bool)`.
    - `inductive UploadStepStatus | completed | continueNext | retryZeroProgress | providerError | outcomeUnknown`; `structure UploadStepResult` (`status : UploadStepStatus`, `nextOffset : Nat`, `nextStalled : Nat`, `resend : Bool`); `uploadChunkStep (sessionUrl : UploadUrl) (st : UploadState) (chunkEnd : Nat) (resp : ChunkResponse) : UploadStepResult`:
      1. Invalid `sessionUrl` -> `.providerError`, `resend := false`.
      2. `.http2xx` -> if `chunkEnd == st.total` then `.completed` (`resend := false`) else `.outcomeUnknown` (`resend := false`).
      3. `.http5xx | .http3xxOther | .transportFailed _` -> `.outcomeUnknown`, `resend := false`.
      4. `.http4xx` -> `.providerError`, `resend := false`.
      5. `.http308 loc range` -> reject invalid `some u` location (`.providerError`, `resend := false`); derive `nextOffset : Option Nat` (`absent` valid ONLY if `st.offset == 0` -> `some 0`; `present lastByte` valid iff `lastByte + 1 < st.total` -> `some (lastByte + 1)`; else `none`); if `none` or `next < st.offset` or `next > chunkEnd` or `next >= st.total` -> `.providerError`, `resend := false`; if `next > st.offset` -> `.continueNext` with `nextOffset := next, nextStalled := 0, resend := false`; else (`next == st.offset`): if `st.stalledCount < 3` -> `.retryZeroProgress` with `nextOffset := st.offset, nextStalled := st.stalledCount + 1, resend := true` else `.providerError`, `resend := false`.
  - **Google Analytics (`D21-03`)**:
    - `inductive AnalyticsTier | reader | writer | admin`; `inductive ResponseCompletion | complete | incompleteSinkIO | incompleteCancelled | incompleteBodyIO`; `inductive AnalyticsErrCode | transportFailed | fileOperationFailed | authFailed | rateLimited | upstreamUnavailable | providerRejected | refreshAndResend`; `structure AnalyticsFailureResult` (`code : AnalyticsErrCode`, `outcomeUnknown : Bool`, `resend : Bool`).
    - `analyticsMapFailure (isGet didRefresh : Bool) (dispatchOutcome : Foundation.Httpx.Outcome) (httpStatus : Option Nat) (responseState : ResponseCompletion) : AnalyticsFailureResult`:
      - Non-GET (`isGet = false`):
        - `httpStatus = none`: `dispatchOutcome == .notDispatched` -> `outcomeUnknown := false, resend := false`; else `outcomeUnknown := true, resend := false`.
        - `httpStatus = some s` with `200 ≤ s ∧ s < 300`: `incompleteSinkIO` -> `fileOperationFailed, outcomeUnknown := true, resend := false`; `incompleteCancelled | incompleteBodyIO` -> `transportFailed, outcomeUnknown := true, resend := false`; `complete` -> `outcomeUnknown := false, resend := false`.
        - `httpStatus = some 401`: `!didRefresh` -> `refreshAndResend, outcomeUnknown := false, resend := true`; `didRefresh` -> `authFailed, outcomeUnknown := false, resend := false`.
        - `httpStatus = some s` in `{400, 403, 404, 409, 422}` -> `providerRejected, outcomeUnknown := false, resend := false`.
        - `httpStatus = some 429` -> `rateLimited, outcomeUnknown := true, resend := false`; `500 ≤ s < 600` -> `upstreamUnavailable, outcomeUnknown := true, resend := false`; other non-2xx -> `outcomeUnknown := true, resend := false`.
      - GET (`isGet = true`): `outcomeUnknown` is always `false`; `401` honors `!didRefresh`.
    - `deleteConfirmValid (confirm targetResource : String) : Bool := confirm == targetResource`.
  - **Google Calendar (`D21-06`)**:
    - `inductive CalendarMode | reader | writer`, `inductive HttpMethod | get | post | put | patch | delete`, `inductive AccessHint | auto | read | write`, `inductive TokenUse | read | write`.
    - `rawApiTokenUse : HttpMethod -> AccessHint -> TokenUse` (every non-`get` unconditionally `.write`; `get` + `write` -> `.write`; `get` + `auto|read` -> `.read`); `calModeAllowsRaw : CalendarMode -> HttpMethod -> AccessHint -> Bool` (`reader` rejects `.write`).
    - `inductive CalTransportCause | noSuchHost | dnsTemporary | connectionRefused | networkUnreachable | canceled | timeout | reset | other`, `calIsTerminalCause : CalTransportCause -> Bool`, `inductive CalRetryDecision | retry | stop | outcomeUnknown`.
    - `calWriteRetry (f : Foundation.Httpx.Failure) (cause : CalTransportCause) (isRateLimit403 : Bool) (retryAfterSec : Option Nat) (attempt maxRetries : Nat) : CalRetryDecision` branching disjointly first on `f.status : Option Int`:
      - `some s` (*Disjoint HTTP response branch*, independent of `f.notDispatched`): `500 ≤ s ∧ s < 600 => .outcomeUnknown`; `s == 429 || (s == 403 && isRateLimit403)` => if `retryAfterSec` is `some ra` with `ra > 60` then `.stop` else if `attempt < maxRetries` then `.retry` else `.stop`; else `.stop`.
      - `none` (*No-response transport branch*, gated on `f.notDispatched = true`): requires `f.notDispatched && !calIsTerminalCause cause` AND `((f.stage == .dns && (cause == .noSuchHost || cause == .dnsTemporary || cause == .networkUnreachable || cause == .other)) || (f.stage == .connect && (cause == .connectionRefused || cause == .networkUnreachable)))` -> if `attempt < maxRetries` then `.retry` else `.stop`, else `.outcomeUnknown`.
- **Required Proved Theorems**:
  1. **Documents disjointness & empty write retry**: `doc_non_meta_disjoint` (`cmd ≠ .metaCmd -> !(docAllows .reader cmd && docAllows .writer cmd)`); post-dispatch write failure yields `Common.WriteRetry.decide .sending true false = .unknown` (never `.retry`).
  2. **Drive resumable upload safety (`D21-05`)**:
     - `upload_5xx_3xx_early2xx_transport_unknown`: `http5xx`, `http3xxOther`, `http2xx` with `chunkEnd < st.total`, and `transportFailed false` (under valid `sessionUrl`) return `status = .outcomeUnknown ∧ resend = false`.
     - `upload_308_zero_progress_bounded`: valid `sessionUrl`, `st.offset < st.total`, `st.offset ≤ chunkEnd`, absent `Range` at `st.offset = 0` OR `present lastByte` with `lastByte + 1 = st.offset` -> when `st.stalledCount < 3` returns `status = .retryZeroProgress ∧ nextStalled = st.stalledCount + 1 ∧ resend = true`; when `st.stalledCount ≥ 3` returns `status = .providerError ∧ resend = false`.
     - `upload_308_forward_resets_stall`: valid `sessionUrl`, valid location, `st.offset < lastByte + 1`, `lastByte + 1 ≤ chunkEnd`, `lastByte + 1 < st.total` -> `status = .continueNext ∧ nextOffset = lastByte + 1 ∧ nextStalled = 0 ∧ resend = false`.
     - `upload_308_invalid_rejects`: regression (`lastByte + 1 < st.offset`), overshoot (`lastByte + 1 > chunkEnd ∨ lastByte + 1 ≥ st.total`), absent `Range` at `st.offset > 0`, invalid `sessionUrl`, or invalid `Location` -> `status = .providerError ∧ resend = false`.
  3. **Analytics response-completion uncertainty, `401` refresh, and delete-confirm (`D21-03`)**:
     - `analytics_pre_dispatch_known`: `isGet = false`, `httpStatus = none`, `dispatchOutcome = .notDispatched` -> `outcomeUnknown = false ∧ resend = false`.
     - `analytics_post_handoff_no_status_unknown`: `isGet = false`, `httpStatus = none`, `dispatchOutcome = .unknown` -> `outcomeUnknown = true ∧ resend = false`.
     - `analytics_2xx_incomplete_unknown`: `isGet = false`, `httpStatus = some s`, `200 ≤ s`, `s < 300`, `responseState ≠ .complete` -> `outcomeUnknown = true ∧ resend = false` (plus `incompleteSinkIO -> code = .fileOperationFailed`).
     - `analytics_401_single_refresh`: `didRefresh = false -> code = .refreshAndResend ∧ resend = true`; `didRefresh = true -> code = .authFailed ∧ outcomeUnknown = false ∧ resend = false`.
     - `analytics_non_get_429_5xx_unknown`: non-GET `429` or `500 ≤ s < 600` -> `outcomeUnknown = true ∧ resend = false`.
     - `deleteConfirmValid_iff`: `deleteConfirmValid c t = true ↔ c = t`.
  4. **Calendar method-first & positive-evidence disjoint retry (`D21-06`)**:
     - `rawApiTokenUse_non_get_always_write`: `m ≠ .get -> rawApiTokenUse m access = .write`, and `calModeAllowsRaw .reader m access = false`.
     - `cal_noStatus_notDispatched_false_unknown`: `f.status = none -> f.notDispatched = false -> calWriteRetry ... = .outcomeUnknown`, plus explicit corollary `cal_unobserved_dns_fallback_unknown` using `Foundation.Httpx.classify { observerAttached := false, preCanceled := false } none (some { isDNS := true })`.
     - `cal_noStatus_terminal_cause_unknown`: `f.status = none -> calIsTerminalCause cause = true -> calWriteRetry ... = .outcomeUnknown` (covering `Stage.dns` with `timeout`, `canceled`, `reset`).
     - `cal_noStatus_tls_or_later_unknown` and `cal_noStatus_allowlisted_retries_iff`.
     - `cal_http_5xx_unknown`, `cal_http_rate_limit_retries_iff` (within `Retry-After ≤ 60` and `attempt < maxRetries`, else `.stop`), and `cal_http_other_status_stops`.

### Deliverable 2: `formal/NokoSpec/Plugins/Google/MarketingServicePolicy.lean`

- **Namespace**: `NokoSpec.Plugins.Google.MarketingServicePolicy`
- **Imports**: `NokoSpec.Common.AssocMap`, `NokoSpec.Common.Rel`
- **Required Types & Functions**:
  - **Google Marketing**:
    - `inductive MarketingTier | reader | writer | deleter | admin`; `inductive MarketingCrate | core | read | write | remove | admin | cli`; `marketingLinkedCrates : MarketingTier -> List MarketingCrate` (4 mutually disjoint tier crates).
    - `inductive MarketingAction | plan | validate | apply`; `def maxCampaignBudgetMicros : Nat := 500000000`; `marketingNetworkCalls : MarketingAction -> Nat` (`plan => 0`); `marketingValidateOnly : MarketingAction -> Bool` (`validate => true`, else `false`); `canApplyCampaign (budgetMicros : Nat) (confirmCustomer targetCustomer : String) : Bool`; `admobAllows : MarketingAction -> Bool` (`plan => true`, else `false`).
    - Multi-step `manager-links` state machine: `inductive LinkStep | invite | lookup | accept`, `structure LinkProgress` (`inviteDone lookupDone acceptDone : Bool`, `halted : Bool`), `stepLink` proving failure at step 2 or 3 halts (`halted = true`) and never repeats an already-completed step.
  - **Google Service**:
    - `inductive ServiceTier | auth | reader | writer | deleter | admin`; `inductive ServiceCrate | core | read | write | remove | admin | cli`; `serviceLinkedCrates`; `inductive ServiceOpKind | readOp | writeOp | deleteOp | billingAdminOp`; `serviceAllows : ServiceTier -> ServiceOpKind -> Bool` (`auth` allows none; `reader` only `readOp`; `writer` only `writeOp`; `deleter` only `deleteOp`; `admin` only `readOp | billingAdminOp`).
    - Billing Admin signed plan & replay store over `Common.Rel.Table String Unit` and `Common.Rel.Txn`: `structure BillingPlan` (`planId expectedDigest actualDigest : String`, `signatureValid : Bool`, `expiresAt : Nat`, `expectedFingerprint liveFingerprint : String`), `inductive BillingError | invalidDigest | invalidSignature | expired | fingerprintDrift | alreadyConsumed`, `applyBillingPlan (now : Nat) (plan : BillingPlan) : Common.Rel.Txn (Common.Rel.Table String Unit) BillingError Unit`.
    - `validQuotaOverride (v : Int) : Bool := v ≥ -1`; `pollNextSleep (interval remaining : Nat) : Nat := min interval remaining`; `canPoll (now deadline : Nat) : Bool := now < deadline`.
    - `inductive ApiKeysErrCode | ok | rateLimited | providerError | clientError`; `apiKeysErrorCode (status : Nat) : ApiKeysErrCode` (`429 => .rateLimited`, `500 ≤ s < 600 => .providerError`).
- **Required Proved Theorems**:
  1. **Marketing isolation & apply gates**: `marketing_tiers_disjoint` (each tier excludes the other 3 tier crates), `marketing_plan_zero_network`, `marketing_validate_forces_validateOnly`, `marketing_apply_requires_confirm_and_cap`, `admob_plan_only`, `link_apply_never_repeats_completed`.
  2. **Service tier disjointness**: `service_auth_zero_ops`, `service_reader_zero_mutations`, `service_writer_rejects_delete_and_billing`, `service_deleter_rejects_write_and_admin`, `service_admin_rejects_write_and_delete`.
  3. **Billing Admin single-use replay & rollback**: `applyBillingPlan_rejects_invalid_without_mutating` (tampered digest, invalid signature, `now ≥ expiresAt`, drifted fingerprint, or already-consumed `planId` -> `.error _` and `Common.Rel.run ... store = store` via `Common.Rel.error_rollback`), and `applyBillingPlan_replay_rejected` (if `applyBillingPlan now plan store = .ok (store', ())`, then `applyBillingPlan now' plan store' = .error .alreadyConsumed` whenever prior checks pass).
  4. **Polling & APIKeys D21-08**: `pollNextSleep_le_remaining`, `canPoll_false_at_or_past_deadline`, `apiKeysErrorCode_429`, `apiKeysErrorCode_5xx`.

---

## 3. Key Pitfalls and Edge Cases

- **Drive `308` preconditions**: Remember `upload_308_zero_progress_bounded` needs `st.offset < st.total` and `st.offset ≤ chunkEnd` so valid zero progress (`nextOffset == st.offset`) is not caught by the `next >= st.total` or `next > chunkEnd` overshoot guard!
- **Calendar `f.status : Option Int`**: Match `f.status` before checking `f.notDispatched` so definitive HTTP `429`/rate-limit `403` remain retryable while `f.status = none` unconditionally requires `f.notDispatched = true`.
- **Billing replay theorem**: In `applyBillingPlan_replay_rejected`, include hypotheses that `plan`'s digest/signature/expiry(`now' < plan.expiresAt`)/fingerprint remain valid so the error reached is specifically `.alreadyConsumed` (not `.expired`)!
- **Executable `#guard` checks**: Cover Drive `308` absent-Range at `offset = 0` vs `offset = 256`, Analytics `200` + `incompleteSinkIO` -> `outcomeUnknown = true`, Calendar `POST /freeBusy` + `access = read` -> `.write` + unobserved DNS fallback -> `.outcomeUnknown` + `some 429` -> `.retry`, Marketing `500_000_001` micros rejected, Billing Admin apply-then-replay -> `.alreadyConsumed`, and `apiKeysErrorCode 429 == .rateLimited` / `apiKeysErrorCode 503 == .providerError`.

---

## 4. Verification Commands and Completion Criteria

Run in foreground from workspace root (read-only against `formal/.lake`):

1. `cd formal && lake env lean -DwarningAsError=true NokoSpec/Plugins/Google/DocsCalendarMutate.lean && lake env lean -DwarningAsError=true NokoSpec/Plugins/Google/MarketingServicePolicy.lean` -> exits `0` with zero warnings and zero errors.
2. `test -f formal/NokoSpec/Plugins/Google/DocsCalendarMutate.lean && test -f formal/NokoSpec/Plugins/Google/MarketingServicePolicy.lean && (grep -rnE '\b(sorry|admit)\b|^\s*axiom\b|implemented_by' formal/NokoSpec/Plugins/Google/DocsCalendarMutate.lean formal/NokoSpec/Plugins/Google/MarketingServicePolicy.lean; s=$?; test "$s" -eq 1)` -> exits `0` (`grep` exit status `1`, zero matches).

### Completion Criteria

- [x] `formal/NokoSpec/Plugins/Google/DocsCalendarMutate.lean` implements all required Documents/Drive, Analytics, and Calendar models, all 4 theorem groups, and `#guard` checks
- [x] `formal/NokoSpec/Plugins/Google/MarketingServicePolicy.lean` implements all required Marketing and Service models, all 4 theorem groups, and `#guard` checks
- [x] Both files pass `lake env lean -DwarningAsError=true` with zero warnings and pass the fail-closed forbidden-construct scan (`test "$s" -eq 1`)
- [x] Progress Log below updated by the implementing worker without modifying `NokoSpec.lean`, `Plugins.lean`, `Google.lean`, `src/`, or `Cargo.toml`

---

## 5. Progress Log

### Session: 2026-11-28 (Test Integrity Revision)
**Tasks Completed**: Addressed W3-TI-001 by including the read crate in Service admin, correcting the tier exclusion theorem for that permitted sharing, and adding an executable isolation guard. Re-ran the scoped Lean and forbidden-construct checks.
**Notes**: Independent re-review remains downstream.

### Session: 2026-11-28 (Wave 1 Implementation)
**Tasks Completed**: Implemented both assigned Lean modules, their domain proofs and executable guards. The combined warning-as-error Lean check and fail-closed forbidden-construct scan both passed.
**Notes**: Formal review and Wave 2 hub wiring remain downstream.

### Session: 2026-11-28 (Wave 3 Plan Creation)
**Tasks Completed**: Plan authored against accepted `design-docs/specs/design-plugins-google-productivity.md`.

## Related Plans

- **Next**: `w3-lean-productivity-ocr-yt-hubs.md` (Wave 2 hub wiring & full `lake build` gate)
- **Governs**: `p3-plugin-ganalytics-gdocs-gcal.md`, `p3-plugin-gmarketing-gservice.md`
