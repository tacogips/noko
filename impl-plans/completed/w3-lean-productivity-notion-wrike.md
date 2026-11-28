# Wave 3 Lean 4 Specification: Notion Tier and Wrike Tier

**Plan ID**: `w3-lean-productivity-notion-wrike`
**Status**: Completed
**Wave**: 1 (Parallelizable; zero dependencies)
**Design Reference**: `design-docs/specs/design-plugins-google-productivity.md#41-notion-cratespluginsnotion`, `#42-wrike-cratespluginswrike`, `#5-upstream-defect-remediation-ledger-d21`, `#62-per-module-models-and-required-proved-theorems`
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## 1. Intent, Context, and Scope

Author complete, warning-free, zero-`sorry`, zero-`admit` Lean 4.36.0 formal specifications and machine-checked proofs for:

1. `formal/NokoSpec/Plugins/Productivity/NotionTier.lean` (`NokoSpec.Plugins.Productivity.NotionTier`): Notion tier isolation (including `publishPage` & `uploadLocalFile`), positive-evidence mutation failure classification composed with `Foundation.Httpx`, `publishPage` non-retryable partial-write disposition, host-authorized confined-root upload boundary (workflow-requested `localFileRoots` subset-constrained to host-authorized roots, `workflowWorkingDir` resolution independent of `pluginCwd`, `<= 20 MiB` cap), scalar-level `safeFilename` (`D21-10`), `ensurePagePath` bounds, and loopback HTTP/1.1 `POST /graphql` guard.
2. `formal/NokoSpec/Plugins/Productivity/WrikeTier.lean` (`NokoSpec.Plugins.Productivity.WrikeTier`): Wrike 3-tier total-order lattice & crate DAG, GraphQL subset limits, exit-code severity lattice (`highestSeverity`), D21-11 HTTPS/port-443/non-GET-refusing redirect policy composed with `Foundation.Httpx`, single uncounted `401` refresh & mutation non-retry, and specialist bounded 10-page outbox reconciliation soundness.

### Scope and Write Ownership

- **Write Paths**: `formal/NokoSpec/Plugins/Productivity/NotionTier.lean`, `formal/NokoSpec/Plugins/Productivity/WrikeTier.lean`, `impl-plans/active/w3-lean-productivity-notion-wrike.md`
- **Shared Paths**: None (do NOT edit `formal/NokoSpec/Plugins/Productivity.lean`, `formal/NokoSpec/Plugins.lean`, or `formal/NokoSpec.lean`; Wave 2 `w3-lean-productivity-ocr-yt-hubs` wires those imports).
- **Non-Goals / Forbidden Changes**:
  - Do NOT edit `src/`, `Cargo.toml`, `mise.toml`, `AGENTS.md`, `CLAUDE.md`, `design-docs/`, `formal/NokoSpec/Common/*`, `formal/NokoSpec/Foundation/*`, or any gated `p3-plugin-*.md` plan.
  - Do NOT run `lake build` concurrently in Wave 1 (use read-only `lake env lean -DwarningAsError=true`).
  - Do NOT use `sorry`, `admit` (avoid naming ANY function/constructor `admit`), custom `axiom`, `@[implemented_by]`, opaque `Float`, or Mathlib imports.

### Existing Patterns to Imitate

- `formal/NokoSpec/Foundation/Httpx.lean:20-22` (`Outcome`), `:117-135` (`RedirectDecision`, `stripRedirectHeaders`), `:206-225` (`stripRedirectHeaders_excludes_sensitive`, `allowHosts_strips_credentials`).
- `formal/NokoSpec/Common/WriteRetry.lean:14-31` (`decide`, `written_never_retries`).

---

## 2. Target Files, Symbols, and Proof Obligations

### Deliverable 1: `formal/NokoSpec/Plugins/Productivity/NotionTier.lean`

- **Namespace**: `NokoSpec.Plugins.Productivity.NotionTier`
- **Imports**: `NokoSpec.Foundation.Httpx`
- **Required Types & Functions**:
  - `inductive NotionRole | reader | writer`; `inductive NotionCrate | core | read | write | cli`; `notionLinkedCrates : NotionRole -> List NotionCrate` (`reader => [core, read, cli]`, `writer => [core, read, write, cli]`); `inductive NotionOpKind | queryOp | mutationOp (destructive : Bool) | publishPage | uploadLocalFile`; `notionAllows : NotionRole -> NotionOpKind -> Bool` (`queryOp => true`, else `role == .writer`).
  - `structure NotionFailure` (`outcome : Foundation.Httpx.Outcome`, `retryable : Bool`); `isRetryableNotionRejection (status : Option Nat) (code : Option String) : Bool` (`status == some 429 || status == some 409 || code == some "rate_limited" || code == some "conflict_error"`); `classifyNotionFailure (isMutation : Bool) (httpxOutcome : Option Foundation.Httpx.Outcome) (status : Option Nat) (code : Option String) : NotionFailure`:
    - When `isMutation = true`: `some .rejected` + `isRetryableNotionRejection` -> `{ outcome := .rejected, retryable := true }`; `some .rejected` otherwise -> `{ outcome := .rejected, retryable := false }`; `some .notDispatched` -> `{ outcome := .notDispatched, retryable := false }`; `some .unknown` or `none` -> `{ outcome := .unknown, retryable := false }`.
  - `publishPage` partial-write disposition: `structure PartialDisposition` (`retryable : Bool`, `retryAfter : Option Nat`, `outcome : Foundation.Httpx.Outcome`); `publishPagePartialDisposition (nonIdempotentSucceeded : Bool) (base : PartialDisposition) : PartialDisposition` (`if nonIdempotentSucceeded then { retryable := false, retryAfter := none, outcome := .unknown } else base`).
  - `publishPage` chunking bounds: `validPublishChunk (topBlocks totalNestedBlocks utf8Bytes : Nat) : Bool := topBlocks ≤ 100 && totalNestedBlocks ≤ 900 && utf8Bytes ≤ 399488`.
  - Host-authorized confined-root upload boundary (shared by `uploadLocalFile` and `publishPage`):
    - Represent canonical symlink-resolved paths as `abbrev PathSegs := List String` with recursive `isPathPrefix : PathSegs -> PathSegs -> Bool` (`[], _ => true; _, [] => false; p :: ps, c :: cs => p == c && isPathPrefix ps cs`) and `inAnyRoot (roots : List PathSegs) (p : PathSegs) : Bool := roots.any (fun r => isPathPrefix r p)`.
    - `resolveUploadPath (workflowWorkingDir _pluginCwd : PathSegs) (isAbsolute : Bool) (target : PathSegs) : PathSegs := if isAbsolute then target else workflowWorkingDir ++ target`.
    - `hostAuthorizedRoots (workflowWorkingDir : PathSegs) (artifactDir : Option PathSegs) (allowedReadRoots : List PathSegs) : List PathSegs`.
    - `effectiveUploadRoots (hostRoots baseRoots requestedLocalFileRoots : List PathSegs) : Option (List PathSegs)`: returns `none` if `!(requestedLocalFileRoots.all (fun r => inAnyRoot hostRoots r))` else `some (baseRoots ++ requestedLocalFileRoots)`.
    - `def maxUploadBytes : Nat := 20 * 1024 * 1024`; `checkConfinedUploadPath (hostRoots baseRoots requestedRoots : List PathSegs) (targetPath : PathSegs) (isRegularFile : Bool) (sizeBytes : Nat) : Bool` (requires `effectiveUploadRoots` is `some eff`, `inAnyRoot eff targetPath`, `isRegularFile`, `0 < sizeBytes`, `sizeBytes ≤ maxUploadBytes`).
  - `safeFilename (s : String) : Bool := !s.isEmpty && s.toList.all (fun c => c != '/' && c != '\\' && c.toNat ≥ 32 && c.toNat ≠ 127)`.
  - `trustedFileUrl (scheme host : String) (allowedHosts : List String) : Bool`, `validRetryAfter (sec : Nat) : Bool := sec ≤ 86400`, `validatePagePath (titles : List String) (scanPages : Nat) : Bool := !titles.isEmpty && titles.length ≤ 10 && titles.all (fun t => !t.isEmpty && t.length ≤ 2000) && scanPages ≤ 100`.
  - Loopback HTTP/1.1 `POST /graphql` guard: `structure LoopbackReq` (`method path host : String`, `hasOrigin hasTransferEncoding hasContentLength : Bool`, `expectedToken authHeader : Option String`), `inductive LoopbackResp | allow | reject400 | reject401 | reject403 | reject404 | reject405`, `isLoopbackHost (h : String) : Bool`, `checkLoopbackRequest : LoopbackReq -> LoopbackResp` (strict guard order: `hasOrigin -> reject403`, `!isLoopbackHost -> reject403`, `hasTransferEncoding || !hasContentLength -> reject400`, `method != "POST" -> reject405`, `path != "/graphql" -> reject404`, `expectedToken = some tok ∧ authHeader != some ("Bearer " ++ tok) -> reject401`, else `allow`).
- **Required Proved Theorems**:
  1. **Tier isolation**: `reader_denies_mutations_and_legacy_writes` (`op ≠ .queryOp -> notionAllows .reader op = false`) and `reader_forbids_write_crate` (`.write ∉ notionLinkedCrates .reader`).
  2. **Mutation outcome & retry safety**: `mutation_unknown_or_missing_not_retryable` (`httpxOutcome = some .unknown ∨ httpxOutcome = none` -> `retryable = false ∧ outcome = .unknown`), `mutation_retry_requires_qualifying_rejection` (`(classifyNotionFailure true httpxOutcome status code).retryable = true -> httpxOutcome = some .rejected ∧ isRetryableNotionRejection status code = true`).
  3. **`publishPage` partial-write & confined-root safety**: `partial_write_forces_non_retryable_unknown`, `resolveUploadPath_ignores_pluginCwd` (`resolveUploadPath wd cwd1 isAbs t = resolveUploadPath wd cwd2 isAbs t`), `requested_root_outside_host_denied` (if `∃ r ∈ requestedRoots, inAnyRoot hostRoots r = false`, `checkConfinedUploadPath ... = false`), `effective_roots_subset_of_host` (via transitivity of `isPathPrefix`, whenever `∀ b ∈ baseRoots, inAnyRoot hostRoots b = true` and `effectiveUploadRoots ... = some eff` and `inAnyRoot eff p = true`, then `inAnyRoot hostRoots p = true`), and `oversize_or_outside_target_denied`.
  4. **`safeFilename` scalar hygiene (`D21-10`)**: `safeFilename_rejects_forbidden_scalars` (`'/' ∈ s.toList ∨ '\\' ∈ s.toList ∨ Char.ofNat 0 ∈ s.toList -> safeFilename s = false`).
  5. **Loopback HTTP guard**: `loopback_origin_rejected_403`, `loopback_non_loopback_host_rejected`, `loopback_transfer_encoding_rejected`, `loopback_bearer_mismatch_401` (with explicit valid origin/host/framing/method/path preconditions).
  6. **`ensurePagePath` bounds**: `validatePagePath_rejects_empty_or_gt10_or_gt100_pages`.

### Deliverable 2: `formal/NokoSpec/Plugins/Productivity/WrikeTier.lean`

- **Namespace**: `NokoSpec.Plugins.Productivity.WrikeTier`
- **Imports**: `NokoSpec.Common.WriteRetry`, `NokoSpec.Foundation.Httpx`
- **Required Types & Functions**:
  - `inductive WrikeTier | reader | writer | admin`; `WrikeTier.rank : WrikeTier -> Nat` (`0, 1, 2`); `tierIncludes (held required : WrikeTier) : Bool := required.rank ≤ held.rank`.
  - `inductive WrikeCrate | core | read | write | admin | cli`; `wrikeLinkedCrates : WrikeTier -> List WrikeCrate` (`reader => [core, read, cli]`, `writer => [core, read, write, cli]`, `admin => [core, read, write, admin, cli]`).
  - `validWrikeGraphQL (chars roots depth : Nat) : Bool := chars ≤ 65536 && roots ≤ 10 && depth ≤ 8`.
  - `highestSeverity (codes : List Nat) : Nat := codes.foldl max 0`.
  - `def wrikeAllowedHosts : List String := ["www.wrike.com", "app-eu.wrike.com", "app-us2.wrike.com"]`; `structure WrikeRedirectReq` (`isGet : Bool`, `originHost scheme targetHost : String`, `port : Nat`, `hasUserinfo : Bool`, `hopCount : Nat`, `headers : List (String × String)`); `wrikeRedirectDecision (req : WrikeRedirectReq) : Foundation.Httpx.RedirectDecision` (if `!req.isGet` -> `.refuse`; if `req.scheme != "https" || req.port != 443 || req.hasUserinfo || req.hopCount ≥ 10 || !wrikeAllowedHosts.contains req.targetHost` -> `.refuse`; else `.follow (if req.targetHost == req.originHost then req.headers else Foundation.Httpx.stripRedirectHeaders [] req.headers)`).
  - `inductive WrikeRetryOutcome | retry | refreshOnce | stop | outcomeUnknown`; `wrikeRetryDecision (isGet didRefresh : Bool) (status : Option Nat) (attempt maxAttempts : Nat) : WrikeRetryOutcome` (`some 401`: if `!didRefresh` then `.refreshOnce` else `.stop`; `!isGet`: NEVER `.retry` — `none | some 429 | some 5xx` -> `.outcomeUnknown`, else `.stop`; `isGet`: retryable `none | 429 | 5xx` retries iff `attempt + 1 < maxAttempts`).
  - Specialist bounded 10-page outbox reconciliation: `structure ReconcileInput` (`pagesScanned : Nat`, `truncated repeatedCursor : Bool`, `correlationMatches : Nat`), `inductive ReconcileOutcome | delivered | remainUncertain | conflictDuplicate`, `reconcileOutbox (inp : ReconcileInput) : ReconcileOutcome`.
- **Required Proved Theorems**:
  1. **Tier lattice & isolation**: `tierIncludes_refl`, `tierIncludes_trans`, `tierIncludes_antisymm`, `tierIncludes_total`, `reader_denies_writer_admin`, `writer_denies_admin`, `lower_tiers_forbid_higher_crates`.
  2. **Redirect & host safety (`D21-11`)**: `wrikeRedirect_refuses_non_get`, `wrikeRedirect_requires_https_443_and_allowed_host`, `wrikeRedirect_cross_host_strips_auth` (reusing `Foundation.Httpx.stripRedirectHeaders`).
  3. **Single `401` refresh & mutation non-retry**: `wrike_second_401_stops`, `wrike_non_get_never_retries` (and connect to `Common.WriteRetry.unsafe_never_retries`).
  4. **Exit severity lattice**: `highestSeverity_nil` (`highestSeverity [] = 0`), `highestSeverity_ge_mem` (`∀ e ∈ codes, e ≤ highestSeverity codes`).
  5. **Specialist reconciliation soundness**: `reconcileOutbox_not_delivered_when_incomplete_or_ambiguous` (`inp.truncated = true ∨ inp.repeatedCursor = true ∨ inp.pagesScanned > 10 ∨ inp.correlationMatches ≠ 1 -> reconcileOutbox inp ≠ .delivered`).

---

## 3. Key Pitfalls and Edge Cases

- **Loopback guard precedence (`NotionTier`)**: State `loopback_bearer_mismatch_401` with explicit preconditions `hasOrigin = false`, `isLoopbackHost host = true`, `hasTransferEncoding = false`, `hasContentLength = true`, `method = "POST"`, `path = "/graphql"` so earlier `403`/`400`/`405`/`404` checks do not shadow `401`.
- **Path containment transitivity (`NotionTier`)**: Prove a tiny 5-line helper `isPathPrefix_trans : isPathPrefix a b = true -> isPathPrefix b c = true -> isPathPrefix a c = true` by induction on `a, b, c`; then `effective_roots_subset_of_host` follows immediately without `String` prefix quirks!
- **Executable `#guard` checks**: Cover Notion `reader` denying `publishPage`/`uploadLocalFile`, `publishPagePartialDisposition true` forcing non-retryable `.unknown`, `checkConfinedUploadPath` rejecting out-of-host `localFileRoots` and `> 20 MiB`, `safeFilename "a/b" == false`, loopback `Origin` -> `.reject403`, Wrike `POST` redirect -> `.refuse`, port `8443` -> `.refuse`, cross-host GET stripping `Authorization`, `highestSeverity [2, 6, 3] == 6`, and `reconcileOutbox` with `truncated = true` or `correlationMatches = 2` not returning `.delivered`.

---

## 4. Verification Commands and Completion Criteria

Run in foreground from workspace root (read-only against `formal/.lake`):

1. `cd formal && lake env lean -DwarningAsError=true NokoSpec/Plugins/Productivity/NotionTier.lean && lake env lean -DwarningAsError=true NokoSpec/Plugins/Productivity/WrikeTier.lean` -> exits `0` with zero warnings and zero errors.
2. `test -f formal/NokoSpec/Plugins/Productivity/NotionTier.lean && test -f formal/NokoSpec/Plugins/Productivity/WrikeTier.lean && (grep -rnE '\b(sorry|admit)\b|^\s*axiom\b|implemented_by' formal/NokoSpec/Plugins/Productivity/NotionTier.lean formal/NokoSpec/Plugins/Productivity/WrikeTier.lean; s=$?; test "$s" -eq 1)` -> exits `0` (`grep` exit status `1`, zero matches).

### Completion Criteria

- [x] `formal/NokoSpec/Plugins/Productivity/NotionTier.lean` implements all required models, all 6 theorem groups, and `#guard` checks
- [x] `formal/NokoSpec/Plugins/Productivity/WrikeTier.lean` implements all required models, all 5 theorem groups, and `#guard` checks
- [x] Both files pass `lake env lean -DwarningAsError=true` with zero warnings and pass the fail-closed forbidden-construct scan (`test "$s" -eq 1`)
- [x] Progress Log below updated by the implementing worker without modifying `NokoSpec.lean`, `Plugins.lean`, `Productivity.lean`, `src/`, or `Cargo.toml`

---

## 5. Progress Log

### Session: 2026-11-28 (Wave 1 implementation)
**Tasks Completed**: Implemented both leaf models, theorem groups, and executable guards. The combined warning-as-error Lean check and fail-closed scan passed; logs are under `tmp/noko-plan-wave-3/w3-lean-productivity-notion-wrike/`.
**Notes**: Formal review and Wave 2 hub wiring remain downstream.

### Session: 2026-11-28 (Wave 3 Plan Creation)
**Tasks Completed**: Plan authored against accepted `design-docs/specs/design-plugins-google-productivity.md`.

## Related Plans

- **Next**: `w3-lean-productivity-ocr-yt-hubs.md` (Wave 2 hub wiring & full `lake build` gate)
- **Governs**: `p3-plugin-notion-wrike.md`
