# Wave 3 Lean 4 Specification: OCR/YouTube Policy, Plugin Hubs, and Full Lake Build Verification

**Plan ID**: `w3-lean-productivity-ocr-yt-hubs`
**Status**: Completed
**Wave**: 2 (Serial integration after all 3 Wave 1 Lean plans complete)
**Design Reference**: `design-docs/specs/design-plugins-google-productivity.md#37-google-document-ocr-cratespluginsgoogle-document-ocr`, `#43-youtube-cratespluginsyoutube`, `#6-lean-4-formal-specifications-formalnokospecplugins`, `#8-inline-clarifications-and-resolved-dispositions`
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## 1. Intent, Context, and Scope

Author the final Wave 3 Lean 4 leaf specification `formal/NokoSpec/Plugins/Productivity/OcrYoutubePolicy.lean`, wire all seven `NokoSpec.Plugins.*` modules through `formal/NokoSpec/Plugins/Google.lean`, `formal/NokoSpec/Plugins/Productivity.lean`, `formal/NokoSpec/Plugins.lean`, and `formal/NokoSpec.lean`, and execute the full authoritative §8 fail-closed `lake build` (`-DwarningAsError=true`) and proof-hygiene gate.

### Scope and Write Ownership

- **Depends On**: `w3-lean-google-gmail-oauth`, `w3-lean-google-docs-cal-mkt-svc`, `w3-lean-productivity-notion-wrike`
- **Write Paths**: `formal/NokoSpec/Plugins/Productivity/OcrYoutubePolicy.lean`, `formal/NokoSpec/Plugins/Google.lean`, `formal/NokoSpec/Plugins/Productivity.lean`, `formal/NokoSpec/Plugins.lean`, `formal/NokoSpec.lean`, `impl-plans/active/w3-lean-productivity-ocr-yt-hubs.md`, `formal/.lake/build`
- **Artifact Roots**: `formal/.lake/build` (gitignored Lake build cache/output directory written by `cd formal && lake build`; tracked as an artifact root rather than a full-content source snapshot)
- **Shared Paths**: None.
- **Non-Goals / Forbidden Changes**:
  - Do NOT modify any `formal/NokoSpec/Common/*.lean`, `formal/NokoSpec/Foundation/*.lean`, or Wave 1 `Plugins/*/*.lean` file (if a Wave 1 module fails `lake build`, report the exact compiler error as a blocker rather than silently weakening proofs).
  - Do NOT edit `src/`, `Cargo.toml`, `mise.toml`, `AGENTS.md`, `CLAUDE.md`, `design-docs/`, or any gated `p3-plugin-*.md` plan.
  - Do NOT use `sorry`, `admit` (avoid naming ANY function/constructor `admit`), custom `axiom`, `@[implemented_by]`, opaque `Float`, or Mathlib imports.

### Existing Patterns to Imitate

- `formal/NokoSpec/Foundation.lean:1-7` and `formal/NokoSpec.lean:1-7`: flat deterministic import lists with zero unused imports.
- `formal/NokoSpec/Common/GoogleTokenSource.lean:4-34` (`Source`, `select`, `explicit_precedence`, `stored_precedence`).
- `formal/NokoSpec/Common/WriteRetry.lean:14-31` (`decide`, `written_never_retries`).

---

## 2. Target Files, Symbols, and Proof Obligations

### Deliverable 1: `formal/NokoSpec/Plugins/Productivity/OcrYoutubePolicy.lean`

- **Namespace**: `NokoSpec.Plugins.Productivity.OcrYoutubePolicy`
- **Imports**: `NokoSpec.Common.GoogleTokenSource`, `NokoSpec.Common.WriteRetry`
- **Required Types & Functions**:
  - **Google Document OCR (`W3-AMEND-01`, `D21-09`)**:
    - `inductive OcrExecutable | ocrReader | ocrWriter | ocrDeleter | ocrFull`; `inductive OcrCrate | core | auth | read | write | delete | cli`; `ocrLinkedCrates : OcrExecutable -> List OcrCrate` (`ocrReader => [core, auth, read, cli]`, `ocrWriter => [core, auth, read, write, cli]`, `ocrDeleter => [core, auth, read, delete, cli]`, `ocrFull => [core, auth, read, write, delete, cli]`).
    - `inductive OcrCapability | reader | writer | deleter`; `inductive OcrHttpMethod | get | post | patch | put | delete`; `classifyOcrMethod (method : OcrHttpMethod) (isBatchDeleteDocuments isListDocuments : Bool) : OcrCapability` (`delete` or `isBatchDeleteDocuments` -> `.deleter`; else `get` or `isListDocuments` -> `.reader`; else `.writer`); `clientAllows (clientCap methodCap : OcrCapability) : Bool := clientCap == methodCap`.
    - `ocrHostForLocation (location : String) : String` (`"global" => "documentai.googleapis.com"`, else `location ++ "-documentai.googleapis.com"`).
    - `canSpliceRawDocument (hasRawDocument hasInlineDocument hasGcsDocument : Bool) : Bool := !hasRawDocument && !hasInlineDocument && !hasGcsDocument`.
    - `inductive OcrPageDecision | fetchNext | done | errorNonReader | errorPageLimit | errorRepeatedToken`; `ocrAllPagesStep (cap : OcrCapability) (pageCount maxPages : Nat) (seenTokens : List String) (nextToken : String) : OcrPageDecision` (`cap != .reader -> errorNonReader`, `nextToken == "" -> done`, `pageCount ≥ maxPages -> errorPageLimit`, `seenTokens.contains nextToken -> errorRepeatedToken`, else `fetchNext`).
    - `ocrPollStep (now deadline interval : Nat) : Option Nat` (`if now ≥ deadline then none else some (min interval (deadline - now))`).
    - `jwtClaimsValid (iat exp : Nat) : Bool := exp == iat + 3600`.
    - `structure OcrFailureOutcome` (`outcomeUnknown : Bool`, `retry : Bool`); `ocrWriteFailureOutcome (cap : OcrCapability) (isTransportOr5xx : Bool) : OcrFailureOutcome` (when `(cap == .writer || cap == .deleter) && isTransportOr5xx`, returns `{ outcomeUnknown := true, retry := false }`).
  - **YouTube (`W3-AMEND-01`, `D21-12`)**:
    - `inductive YouTubeExecutable | youtubeReader | youtubeFull`; `inductive YouTubeCrate | core | read | write | cli`; `youtubeLinkedCrates : YouTubeExecutable -> List YouTubeCrate` (`youtubeReader => [core, read, cli]`, `youtubeFull => [core, read, write, cli]`).
    - `inductive YouTubeAction | read | collect | write`; `youtubePinnedExecutable : YouTubeAction -> YouTubeExecutable` (`read | collect => youtubeReader`, `write => youtubeFull`).
    - `inductive YouTubeScope | readonly | forceSsl`; `inductive YouTubeOpKind | readOp | writeOp`; `youtubeScopeAllows : YouTubeScope -> YouTubeOpKind -> Bool` (`readonly => op == .readOp`, `forceSsl => true`).
    - `channelGuard (authenticatedChannelId targetChannelId : String) : Bool := !authenticatedChannelId.isEmpty && authenticatedChannelId == targetChannelId`.
    - `validUploadSessionUrl (scheme host path : String) (hasUserinfo hasPort : Bool) : Bool := scheme == "https" && host == "www.googleapis.com" && path == "/upload/youtube/v3/videos" && !hasUserinfo && !hasPort`.
    - `validVideoUpload (sizeBytes titleLen descBytes : Nat) : Bool` (`sizeBytes ≤ 256 * 1024 * 1024 * 1024`, `1 ≤ titleLen ≤ 100`, `descBytes ≤ 5000`); `validCaptionUpload (sizeBytes nameLen : Nat) : Bool` (`sizeBytes ≤ 100 * 1024 * 1024`, `1 ≤ nameLen ≤ 150`).
    - `youtubeChunkFailureDecision : Common.WriteRetry.Decision := Common.WriteRetry.decide .sending true false`; `youtubeCredPrecedence (hasAccessToken hasTokenStoreJson hasSavedFile : Bool) : Common.GoogleTokenSource.Source := Common.GoogleTokenSource.select hasAccessToken hasTokenStoreJson hasSavedFile false`.
- **Required Proved Theorems**:
  1. **OCR compile-time tier reachability & capability partition**: `ocrReader_forbids_write_delete`, `ocrWriter_forbids_delete`, `ocrDeleter_forbids_write`, `ocr_delete_and_batchDelete_always_deleter`, `clientAllows_exact_match`.
  2. **OCR splice, pagination, polling, JWT, and write safety**: `canSpliceRawDocument_rejects_conflicts`, `ocrAllPages_rejects_non_reader`, `ocrAllPages_rejects_repeated_token`, `ocrAllPages_enforces_maxPages`, `ocrPollStep_stops_at_deadline`, `ocrPollStep_bounds_sleep`, `jwtClaimsValid_iff`, `ocr_write_delete_transport_5xx_unknown_no_retry`.
  3. **YouTube compile-time reachability, scope, channel guard, upload, and credential precedence**: `youtube_read_collect_pin_reader`, `youtubeReader_forbids_write`, `youtube_readonly_forbids_write`, `channelGuard_rejects_mismatch`, `validUploadSessionUrl_requires_https_google_path`, `youtube_failed_chunk_never_retries` (via `Common.WriteRetry.written_never_retries`), `youtube_cred_precedence` (via `Common.GoogleTokenSource.{explicit_precedence,stored_precedence}`).

### Deliverable 2: Hub and Root Import Wiring (4 Files)

- `formal/NokoSpec/Plugins/Google.lean`: exact imports:
  - `import NokoSpec.Plugins.Google.GmailTier`
  - `import NokoSpec.Plugins.Google.GoogleOAuthScope`
  - `import NokoSpec.Plugins.Google.DocsCalendarMutate`
  - `import NokoSpec.Plugins.Google.MarketingServicePolicy`
- `formal/NokoSpec/Plugins/Productivity.lean`: exact imports:
  - `import NokoSpec.Plugins.Productivity.NotionTier`
  - `import NokoSpec.Plugins.Productivity.WrikeTier`
  - `import NokoSpec.Plugins.Productivity.OcrYoutubePolicy`
- `formal/NokoSpec/Plugins.lean`: exact imports:
  - `import NokoSpec.Plugins.Google`
  - `import NokoSpec.Plugins.Productivity`
- `formal/NokoSpec.lean`: preserve all 7 existing imports (`Common.{AssocMap,ListLemmas,Rel,WriteRetry,GoogleTokenSource,TomlSubset}`, `Foundation`) and append `import NokoSpec.Plugins`.

---

## 3. Key Pitfalls and Edge Cases

- **Wave 1 read-only `Routine.lean` `def admit`**: `formal/NokoSpec/Foundation/Routine.lean:65` defines `def admit`, so global scans check `\bsorry\b` across `NokoSpec NokoSpec.lean` while the Wave 3 scan checks `\b(sorry|admit)\b` across `NokoSpec/Plugins NokoSpec/Plugins.lean NokoSpec.lean`. Both MUST use `(grep ...; s=$?; test "$s" -eq 1)` (never `! grep`).
- **Executable `#guard` checks in `OcrYoutubePolicy.lean`**: Verify `ocrReader` excludes `.write`/`.delete`, `classifyOcrMethod .post true false == .deleter`, `canSpliceRawDocument true false false == false`, `ocrPollStep 10 10 5 == none`, `ocrWriteFailureOutcome .writer true == { outcomeUnknown := true, retry := false }`, `youtubePinnedExecutable .collect == .youtubeReader`, `channelGuard "ch1" "ch2" == false`, and `validUploadSessionUrl "http" "www.googleapis.com" "/upload/youtube/v3/videos" false false == false`.

---

## 4. Verification Commands and Completion Criteria

Run in foreground from workspace root:

1. **Authoritative §8 Fail-Closed Gate**:
   `cd formal && for f in NokoSpec.lean NokoSpec/Plugins.lean NokoSpec/Plugins/Google.lean NokoSpec/Plugins/Productivity.lean NokoSpec/Plugins/Google/GmailTier.lean NokoSpec/Plugins/Google/GoogleOAuthScope.lean NokoSpec/Plugins/Google/DocsCalendarMutate.lean NokoSpec/Plugins/Google/MarketingServicePolicy.lean NokoSpec/Plugins/Productivity/NotionTier.lean NokoSpec/Plugins/Productivity/WrikeTier.lean NokoSpec/Plugins/Productivity/OcrYoutubePolicy.lean; do test -f "$f" || { echo "MISSING: $f" >&2; exit 1; }; done && grep -qE '^import NokoSpec\.Plugins$' NokoSpec.lean && grep -qE '^import NokoSpec\.Plugins\.Google$' NokoSpec/Plugins.lean && grep -qE '^import NokoSpec\.Plugins\.Productivity$' NokoSpec/Plugins.lean && grep -qE '^import NokoSpec\.Plugins\.Google\.GmailTier$' NokoSpec/Plugins/Google.lean && grep -qE '^import NokoSpec\.Plugins\.Google\.GoogleOAuthScope$' NokoSpec/Plugins/Google.lean && grep -qE '^import NokoSpec\.Plugins\.Google\.DocsCalendarMutate$' NokoSpec/Plugins/Google.lean && grep -qE '^import NokoSpec\.Plugins\.Google\.MarketingServicePolicy$' NokoSpec/Plugins/Google.lean && grep -qE '^import NokoSpec\.Plugins\.Productivity\.NotionTier$' NokoSpec/Plugins/Productivity.lean && grep -qE '^import NokoSpec\.Plugins\.Productivity\.WrikeTier$' NokoSpec/Plugins/Productivity.lean && grep -qE '^import NokoSpec\.Plugins\.Productivity\.OcrYoutubePolicy$' NokoSpec/Plugins/Productivity.lean && lake build && (grep -rnE '\bsorry\b' NokoSpec NokoSpec.lean; s=$?; test "$s" -eq 1) && (grep -rnE '\b(sorry|admit)\b' NokoSpec/Plugins NokoSpec/Plugins.lean NokoSpec.lean; s=$?; test "$s" -eq 1)` -> exits `0`.
2. **Custom Axiom & Escape Scan**:
   `(grep -rnE '^\s*axiom\b|implemented_by' formal/NokoSpec formal/NokoSpec.lean; s=$?; test "$s" -eq 1)` -> exits `0`.

### Completion Criteria

- [x] `formal/NokoSpec/Plugins/Productivity/OcrYoutubePolicy.lean` implements all required OCR and YouTube models, all 3 theorem groups, and `#guard` checks
- [x] All 4 hub/root files (`Google.lean`, `Productivity.lean`, `Plugins.lean`, `NokoSpec.lean`) wire all 10 exact import edges while preserving existing `Common` and `Foundation` imports
- [x] Full §8 fail-closed gate (11 files, 10 import edges, `lake build` with `-DwarningAsError=true`, global `\bsorry\b` exit `1`, Wave 3 `\b(sorry|admit)\b` exit `1`) and custom-axiom scan exit `0`
- [x] Progress Log below updated by the implementing worker

---

## 5. Progress Log

### Session: 2026-11-28 (Wave 3 Plan Creation)
**Tasks Completed**: Plan authored for Wave 2 `OcrYoutubePolicy.lean`, plugin hub wiring, and full §8 fail-closed `lake build` verification.

### Session: 2026-11-28 (Wave 2 implementation)
**Tasks Completed**: Implemented OCR and YouTube policy models, proofs and guards; wired all plugin imports; `cd formal && lake build` passed with warnings treated as errors. The full §8 fail-closed integration gate and custom-axiom/escape scan both passed (exit 0); formal review remains downstream.

## Amendment 2026-11-28 (blocked-wave-scope-or-contract, round 1)

- **Blocker Resolved**: Wave 2 Step 6 worker blocked because the required authoritative verification command `cd formal && lake build` writes compiled `.olean`/`.ilean`/IR build artifacts under `formal/.lake/build`, which was outside `writePaths` and not declared in `artifactRoots`.
- **Scope & Artifact-Root Authorization**: Added `formal/.lake/build` to `writePaths` and declared `artifactRoots: ["formal/.lake/build"]` for `w3-lean-productivity-ocr-yt-hubs`. `formal/.lake/build` is gitignored (`.gitignore:58`), contains generated Lake build outputs only, and is tracked by the native runtime as a bounded artifact digest/count manifest rather than a full-content source snapshot. The canonical build procedure remains `cd formal && lake build` as specified in the §8 fail-closed gate.
- **Accepted Predecessors & Unchanged Guardrails**: Previously accepted Wave 1 plans (`w3-lean-google-gmail-oauth`, `w3-lean-google-docs-cal-mkt-svc`, `w3-lean-productivity-notion-wrike`) are preserved as `acceptedDependencies` with zero source modifications. `sharedPaths` remains empty; `planId` stays `w3-lean-productivity-ocr-yt-hubs`; and all D17/D21 restrictions forbidding edits to `src/`, `Cargo.toml`, `mise.toml`, `AGENTS.md`, `CLAUDE.md`, `design-docs/`, `formal/NokoSpec/{Common,Foundation}/*`, Wave 1 `Plugins/*/*.lean` files, and gated `p3-plugin-*.md` plans remain strictly in force.

## Related Plans

- **Depends On**: `w3-lean-google-gmail-oauth.md`, `w3-lean-google-docs-cal-mkt-svc.md`, `w3-lean-productivity-notion-wrike.md`
- **Governs**: `p3-plugin-ocr-youtube.md`
