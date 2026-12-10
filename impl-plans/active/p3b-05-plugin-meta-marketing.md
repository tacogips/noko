# IMPL-03B Wave 4: Meta Marketing Official Plugin & Trusted-Head Broker (`crates/plugins/meta-marketing`, 4 Binaries)

**Plan ID**: `p3b-05-plugin-meta-marketing`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p3-plugin-meta-tiktok.md`
**Depends On**: `p3b-02b-scaffold-web-storage-apple`
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1.2–§1.4, §2.3, §7.2(1), §8 W4-D21-04); `formal/NokoSpec/Plugins/SocialWebApple/SocialTierPolicy.lean`

---

## 1. Intent, Context, and Non-Goals

Implement the 4-way compile-time-isolated Meta Marketing plugin (`noko-plugin-meta-{core,catalog,read,deleter,trustedhead,journal,write,cli-reader,cli-deleter,cli-writer,cli-broker}`) and all 4 binaries (`noko-meta-marketing-{reader,writer,deleter,trusted-head-broker}`), including the safe `tokio::net::UnixStream::peer_cred` distinct-UID trusted-head broker, schema v3 hash-chained `DurableMutationJournal` + `BrokeredJournal`, `MutationPolicy`/`SpendSafety` V1, Plan->Confirm->Apply->Reconcile pipeline, `F2` fail-closed direct-apply denial, and 7-priority GET retry table.

**Non-Goals**:
- Do NOT register `noko-meta-marketing-trusted-head-broker` in `crates/plugins/meta-marketing/noko-plugin.toml` (`IMPL-03B-DR-02`).
- Do NOT edit `Cargo.toml`, `Cargo.lock`, or any other plugin/foundation crate.
- Do NOT use `unsafe` code (`tokio::net::UnixStream::peer_cred` provides safe `LOCAL_PEERCRED`/`SO_PEERCRED` under `unsafe_code = "forbid"`).

### Write Ownership

- **writePaths**: `crates/plugins/meta-marketing/noko-plugin.toml`, `crates/plugins/meta-marketing/core/src`, `crates/plugins/meta-marketing/core/tests`, `crates/plugins/meta-marketing/catalog/src`, `crates/plugins/meta-marketing/catalog/tests`, `crates/plugins/meta-marketing/read/src`, `crates/plugins/meta-marketing/read/tests`, `crates/plugins/meta-marketing/deleter/src`, `crates/plugins/meta-marketing/deleter/tests`, `crates/plugins/meta-marketing/trustedhead/src`, `crates/plugins/meta-marketing/trustedhead/tests`, `crates/plugins/meta-marketing/journal/src`, `crates/plugins/meta-marketing/journal/tests`, `crates/plugins/meta-marketing/write/src`, `crates/plugins/meta-marketing/write/tests`, `crates/plugins/meta-marketing/cli-reader/src`, `crates/plugins/meta-marketing/cli-reader/tests`, `crates/plugins/meta-marketing/cli-deleter/src`, `crates/plugins/meta-marketing/cli-deleter/tests`, `crates/plugins/meta-marketing/cli-writer/src`, `crates/plugins/meta-marketing/cli-writer/tests`, `crates/plugins/meta-marketing/cli-broker/src`, `crates/plugins/meta-marketing/cli-broker/tests`, `bins/noko-meta-marketing-reader/src`, `bins/noko-meta-marketing-writer/src`, `bins/noko-meta-marketing-deleter/src`, `bins/noko-meta-marketing-trusted-head-broker/src`, `impl-plans/active/p3b-05-plugin-meta-marketing.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `["target", ".mise/cache"]`

---

## 2. Existing Code to Imitate & File-Level Changes

Imitate `crates/plugins/google-marketing/` (4-tier isolation) and `crates/foundation/noko-fsafe/src/root.rs`.

1. **`core` + `catalog`**:
   - `ApiVersion`, `GraphPath` (relative allowlisted segments only), `GraphQuery` (no reserved names), 4 MiB response cap, token-level duplicate-key JSON validator rejecting duplicate keys at any depth, `ValidationError`, `Sanitize`, lowercase SHA-256 `Digest` (`ring`), `SecureLocalFile` over `noko-fsafe` (1 MiB cap, `O_NOFOLLOW`, owner/mode check, atomic replace + dir fsync).
   - `catalog`: per-tier static projection tables (`reader_ops`, `writer_ops`, `deleter_ops`) so each binary links only its own surface.
2. **`read` + `cli-reader` + `bins/noko-meta-marketing-reader`**:
   - Exact 7-priority GET retry table (`MaxAttempts = 3`, bounded delay/elapsed): (1) `CauseTimeout` anywhere -> retryable; (2) `Offline` anywhere -> retryable; (3) `StageConnect + ConnectionRefused` -> retryable; (4) `CauseReset` at `RequestWriting+` -> retryable; (5) remaining `StageDNS` -> terminal; (6) remaining `StageTLS` -> terminal; (7) other -> terminal. HTTP `429`/`5xx` retry under budget; `Collect` caps pages/items/bytes; `CursorFromNext` validates pinned host/version.
3. **`deleter` + `cli-deleter` + `bins/noko-meta-marketing-deleter`**:
   - `RefuseRedirects` on all DELETE calls (including same-host `307`/`308`); zero retries.
4. **`trustedhead` + `cli-broker` + `bins/noko-meta-marketing-trusted-head-broker`** (ZERO dep on `meta-core`):
   - Wire protocol schema 1 (`readHead`, `compareAndSetHead`), 4-byte BE length-prefixed frames `1..=8192` bytes, safe `tokio::net::UnixStream::peer_cred()` UID verification on both server and client (fail closed on non-Unix).
   - OS permission contract: `--state-dir` broker-owned exact `0700` (no symlink), `.head` `0600`, `.head.lock`, `--socket` strictly outside `--state-dir`; socket parent broker-owned exact `0750` (no symlink/group-write/world bits); refuse pre-existing socket, create `0660`, enforce `writer_uid != broker_uid` (with test-only peer-UID injector trait so unit tests exercise distinct-UID pass and same-UID deny without root); denial stderr `{"ok":false,"error":"broker configuration or request denied"}` exit 2.
5. **`journal` + `write` + `cli-writer` + `bins/noko-meta-marketing-writer`**:
   - Schema v3 `DurableMutationJournal` (SHA-256 length-prefixed record names/identities, hash-chained events, `.namespace`, `.retired`, `.lock`, `prepare`/`transition`/`reconcile`/`compact`/`rotate_namespace`, checkpoint fault injection) + `BrokeredJournal` one-step CAS sync.
   - `MutationPolicy` (`classify_risk`: denied term dominates -> `.denied`, else spend -> highImpact -> low) and `SpendSafety` V1 (`authorize_spend(mode, liability_cents)` authorizes iff `VerifiedNonBillableTest && liability_cents == 0`; maps to `SocialTierPolicy.meta_denied_term_never_below_denied` & `meta_spend_only_verified_zero_liability`).
   - Plan schema v5 (900s expiry, pipe-joined SHA-256 digests, `--confirm-account == adAccount`). `Apply`: `prepared -> inFlight` before at most ONE physical POST with `RefuseRedirects`; `2xx -> succeeded` (terminal); eligible `4xx -> failedSafeToRetry` (never auto-retried); `3xx` or transport ambiguity -> `outcomeUnknown` (exit 70), exiting ONLY via `Reconcile(VerifiedEffect | VerifiedNoEffect)` (`Pending`/`Unavailable` remain `outcomeUnknown`).
   - **W4-D21-04 `F2`**: Unjournaled `graph post --apply true` returns `policyDenied` (exit 6) BEFORE resolving `META_ACCESS_TOKEN` or touching HTTP; offline `graph post --plan-out` supported. Object builders force `status=PAUSED`; 64 KiB streaming multipart upload with per-chunk `fstat` identity check; public transport upload returns `ErrPolicyDenied`.

---

## 3. Key Pitfalls & Test Matrix

- **Pitfalls**: Evaluate `CauseTimeout` and `Offline` strictly BEFORE `StageDNS`/`StageTLS` in GET retry classification. Check `F2` direct-apply denial BEFORE credential lookup. Keep `trustedhead` and `cli-broker` free of `meta-core` imports.
- **Required Tests** (mapping 1:1 to `SocialTierPolicy.lean` + `proptest`):
  - Direct unjournaled `graph post --apply true` -> `policyDenied` exit 6, zero credential/HTTP calls (`meta_f2_direct_apply_always_denied`).
  - Denied term combined with benign/highImpact/spend terms -> always `RiskLevel::Denied` (`meta_denied_term_never_below_denied`).
  - `SpendSafety` across all `(AccountMode, liability_cents)` -> authorized iff `(VerifiedNonBillableTest, 0)` (`meta_spend_only_verified_zero_liability`).
  - Journal `succeeded` terminal under all events; `outcomeUnknown` stays unknown on `pending`/`unavailable` and exits only on `verifiedEffect`/`verifiedNoEffect`.
  - Writer POST and Deleter DELETE receiving same-host `307`/`308` -> refused (`outcomeUnknown` exit 70 on writer).
  - Broker wrong dir mode (`0755`/`0770`), symlink state/socket dir, socket inside state dir, existing socket, same peer UID -> exit 2 denial line.
  - Duplicate JSON key at nested depth -> rejected; `(StageDNS, CauseTimeout)` on reader GET -> retryable.

---

## 4. Verification & Completion Criteria

Run in foreground:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-meta-core -p noko-plugin-meta-catalog -p noko-plugin-meta-read -p noko-plugin-meta-deleter -p noko-plugin-meta-trustedhead -p noko-plugin-meta-journal -p noko-plugin-meta-write -p noko-plugin-meta-cli-reader -p noko-plugin-meta-cli-deleter -p noko-plugin-meta-cli-writer -p noko-plugin-meta-cli-broker -p noko-meta-marketing-reader -p noko-meta-marketing-writer -p noko-meta-marketing-deleter -p noko-meta-marketing-trusted-head-broker -- --check` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-meta-core -p noko-plugin-meta-catalog -p noko-plugin-meta-read -p noko-plugin-meta-deleter -p noko-plugin-meta-trustedhead -p noko-plugin-meta-journal -p noko-plugin-meta-write -p noko-plugin-meta-cli-reader -p noko-plugin-meta-cli-deleter -p noko-plugin-meta-cli-writer -p noko-plugin-meta-cli-broker -p noko-meta-marketing-reader -p noko-meta-marketing-writer -p noko-meta-marketing-deleter -p noko-meta-marketing-trusted-head-broker --all-targets --locked -- -D warnings` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-meta-core -p noko-plugin-meta-catalog -p noko-plugin-meta-read -p noko-plugin-meta-deleter -p noko-plugin-meta-trustedhead -p noko-plugin-meta-journal -p noko-plugin-meta-write -p noko-plugin-meta-cli-reader -p noko-plugin-meta-cli-deleter -p noko-plugin-meta-cli-writer -p noko-plugin-meta-cli-broker -p noko-meta-marketing-reader -p noko-meta-marketing-writer -p noko-meta-marketing-deleter -p noko-meta-marketing-trusted-head-broker --locked` -> exit 0.

- [ ] All 11 Meta library crates and 4 isolated binaries implemented (`< 1000` lines/file, `unsafe_code = "forbid"`).
- [ ] All offline/proptest Lean-invariant tests and verification commands pass under `--locked`; Progress Log updated.

---

## Progress Log

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B` Wave 4.

### Session: 2026-11-29 (implementation in progress)
- Added partial Meta core validation, tier catalog, reader/deleter transports and CLIs, mutation policies, journal state/record primitives, and trusted-head broker.
- Remaining: full query and operation allowlists, reader retry and cancellation behavior, complete writer Plan/Confirm/Apply/Reconcile and upload, journal namespace/rotation and broker synchronization, and broker filesystem race and end-to-end coverage. Acceptance criteria remain unchecked pending completion and final verification.
- Final scoped fmt and clippy passed; nextest passed 23 tests (logs: `final-fmt-02.log`, `final-clippy-02.log`, `final-nextest-02.log` under plan evidence directory). These checks do not establish functional completeness. Broker pathname binding race and cross-UID integration remain unresolved.

### Continuation: 2026-11-29
- Added reader query validation, secure files, bounded collection and retry, typed reader routes, redirect tests, writer plan output and journal-first primitives, namespace rotation and fault recovery, broker CAS coordination, and fd-relative lock hardening.
- Scoped fmt, clippy and nextest passed on final source; nextest ran 50 tests (logs `continuation-final-02-{fmt,clippy,nextest}.log` in plan evidence).
- Still incomplete: production brokered apply and interrupted-CAS recovery, trusted mutation classification, compaction and complete multipart upload; reader collection CLI and typed deleter commands; pathname socket-bind race and distinct-UID end-to-end testing. Both acceptance criteria remain unchecked.

### Continuation 2: 2026-11-29
- Added bounded reader collection CLI, typed deleter routing, broker state and socket-group checks, broker-authenticated writer seams and conservative paused payload classification.
- Scoped fmt and clippy passed; nextest passed 58 tests (plan evidence `continuation2-final-{fmt,clippy,nextest}.log`).
- Remaining: production apply wiring, complete classifier and interrupted-CAS recovery, journal compaction, full multipart upload, multi-page and distinct-UID integration tests, and broker pathname-bind race. Acceptance criteria remain unchecked.

### Continuation: 2026-12-03 (P11-CAP-META-APPLY)
- Added an explicit broker-authenticated plan apply command for the existing paused-only mutation policy, preserving direct-apply denial, and added version handling to the writer and trusted-head broker binaries.
- In-flight recovery marks the outcome unknown without resending. A crash between the local journal write and trusted-head CAS still leaves a fail-closed mismatch; safe recovery requires changes to the journal crate outside this slice's write set.
- Distinct-UID end-to-end broker/mock transport coverage and interrupted-CAS recovery remain outstanding. Acceptance criteria remain unchecked.
- Scoped formatting and strict Clippy passed; locked offline nextest passed 37 tests. Both version smokes passed. Evidence: `target/IMPL-07/evidence/P11-CAP-META-APPLY/`.

### Review repair: 2026-12-03 (P11-CAP-META-APPLY)
- Offline plan creation now enforces the same account/path binding as apply. Non-Unix apply returns unsupportedPlatform before inspecting inputs or resolving credentials.
- The current account-path binding and exact paused-only classifier exclude existing object-ID mutation paths and useful Graph creation bodies; object-to-account binding and a fuller classifier remain necessary before practical production use. CLI reconciliation and distinct-UID end-to-end coverage remain outstanding.

### Continuation: 2026-12-03 (P11-CAP-META-FIX)
- Historical note: the following verification gaps were subsequently updated by the review repair below.
- Restored offline plan path compatibility, added brokered CLI reconciliation and an already-applied result, and covered a journaled mock Graph POST using a test-only origin.
- Interrupted local-journal/trusted-head CAS recovery remains fail-closed: implementing a safe authenticated recovery protocol requires substantive changes to the journal crate, which is outside this slice's write set. Successful distinct-UID brokered mock apply, CLI crash recovery, and end-to-end brokered reconciliation remain unverified.
- Acceptance criteria remain unchecked; verification evidence is under `target/IMPL-07/evidence/P11-CAP-META-FIX/`.

### Review repair: 2026-12-03 (P11-CAP-META-FIX)
- Added mock-backed brokered apply and CLI recovery, reconciliation, and already-applied coverage, plus the original offline account/path regression case.
- Brokered apply still rejects object-ID paths until an authenticated object-to-account binding is available. Interrupted local-journal/trusted-head CAS recovery remains fail-closed and requires a journal-crate follow-up.

### Continuation: 2026-12-03 (P11-CAP-META-FIX2)
- Added a trusted-head-reserved intent protocol for new journal transitions and recovery at persistence boundaries; historical local-ahead states lacking an authenticated intent remain denied.
- Sealed the trusted journal interface and added CLI dispatch and pending/unavailable reconciliation tests using a test-only adapter. A cross-crate test-support feature remains unavailable without a manifest change.
- Scoped formatting, strict Clippy, locked offline Meta nextest (79 passed, one skipped; one existing reader test reported leaky), and architecture nextest (28 passed) succeeded. Logs: `target/IMPL-07/evidence/P11-CAP-META-FIX2/`.
