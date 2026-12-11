# Media authority and HTTP speech synthesis

**Status**: Completed for Phase 6 (deferred items listed in p6-closeout-ledger.md)  
**Design Reference**: Completed d20-media-production-opus-42106ec design report, sections Common architecture and Route 1  
**Created**: 2026-12-01  
**Last Updated**: 2026-12-01

## Scope

Implement the M0 trusted grant, routing and bounded artifact custody and the M1 HTTP text-to-speech providers through the catalog driver. Apple, command, playback, audio-segments and video-frames remain separate milestones.

## Tasks

- [x] M0 (delivered scope; residuals IMPL-11 P6C-D5): Host-owned media authority, dispatch and bounded safe publication; preserve the existing speech route.
- [x] M1 (delivered scope; residuals IMPL-11 P6C-D5): OpenAI, ElevenLabs and VoiceVox actual HTTP synthesis with bounded responses, cancellation, redirect refusal and redacted errors.
- [x] Exercise synthetic loopback requests through the catalog driver, including failure and custody boundaries (`target/IMPL-06/p6-closeout/P6C-08b/tests.log`).
- [x] Focused tests passed in `target/IMPL-06/p6-closeout/P6C-08b/tests.log`; final workspace Nextest, strict Clippy and LOC passed in `target/IMPL-06/p6-closeout/P6C-12b/{nextest,clippy,loc}.log`.

## Progress Log

### Session: 2026-12-01

Implementation started from the completed Opus design. Provider transport and host integration are being developed independently. Other workers own server Work/Web and Runner fanout.

### Session: 2026-12-01 — partial implementation

HTTP provider transport and a catalog-driver OpenAI path are implemented. The host checks its grant, renders authored configuration, bounds responses, validates audio signatures and publishes through an exclusive rename. Synthetic provider wire tests cover all three providers. M0 and M1 remain in progress: generalized media attachment projection, cache/manifest and integrity checks, expiry, playback, complete grant and catalog-driver failure coverage, speech attachment rebind, and publication cancellation fencing remain outstanding. Apple/command, audio-segments and video-frames remain separate targets.

### Session: 2026-12-01 — custody and projection

Added pinned-root custody with bounded manifests and hashes, per-host cache validation and regeneration on tampering, and host-allowlisted media projection including speech rebinding. The cache is in memory: reopening an adapter regenerates unless a trusted reference is supplied; disk manifests do not establish authority. M0 remains in progress pending durable trusted replay, cancellation and overlapping-writer end-to-end evidence, authenticated catalog rebind coverage, and partial-failure/reopen coverage. M1 remains in progress pending complete catalog-driver failure and provider coverage, expiry and playback decisions. Later media routes remain separate milestones.

### Session: 2026-12-01 — local synthesis groundwork

Extracted reusable command admission and lifecycle handling, retaining an optional custody owner until verified shutdown. A synthetic unverified-shutdown test passes. Apple and command synthesis remain unimplemented: process-written output needs bounded trusted staging retained through teardown and integration with the media grant and catalog driver. Audio Segments and Video Frames remain follow-up. Focused adapter tests and strict adapter Clippy passed; strict server Clippy encountered a warning in the concurrently developed media custody module. Verification logs are in `target/m2-verification/`.

### Session: 2026-12-01 — publication hardening (partial)

Serialized publication within one media host and reused its first verified winner. Failed writes clean up only the unique files owned by that attempt. Added manifest tampering, injected post-rename failure, competing publication, and catalog-path cache/cancellation coverage. Durable authority across reopen, cross-host/process ordering, crash reconciliation, and an atomic cancellation/commit fence remain open. The artifact manifest and output root alone cannot authenticate a binding when both are mutable; a separate host-controlled durable authority and its root admission/recovery rules are required. M0 and M1 remain in progress.

Verification: locked offline `noko-server` media tests passed 9/9 and catalog media dispatch passed 1/1; logs are `target/m0-media-verification/media-tests-final.log` and `target/m0-media-verification/catalog-tests-final.log` (exit 0). Strict server Clippy exited 101 on existing `home_assistant.rs` warnings; complete log `target/m0-media-verification/server-clippy.log`.

### Session: 2026-12-01 — durable authority (partial)

Provisioned a private host-state authority separate from the artifact root. SQLite compare-and-swap records the exact grant and request identity and selected typed reference; rereads validate the authority, manifest and artifact bytes. Independent authority instances share the first committed winner, and a reconstructed catalog driver reuses it. Cancellation observed before the CAS removes the attempt's files; once the CAS commits, publication wins a concurrent cancellation. Known losing attempts clean only their own files. An ambiguous CAS error retains its candidate to avoid deleting a possibly committed winner.

M0 remains in progress: pathname-based SQLite opens retain a same-user directory replacement race despite identity checks; crash and ambiguous-commit orphan reconciliation and cross-process catalog verification remain open. M1 and later routes remain in progress as previously recorded.

Verification: locked offline server media tests passed 7/7 and catalog media dispatch passed 1/1; strict server Clippy and touched Rust file line checks passed. All exited 0; complete logs: `target/m0-media-authority-verification/media-tests-final.log`, `catalog-tests-final.log`, `clippy-final.log`, and `line-counts.log` in the same directory.

### Session: 2026-12-01 — admitted binding storage (partial)

The binding database now uses the descriptor-bound cache admission and VFS under the separate private host-state root. Its root identity comes from the same pinned directory held by the media host. A dedicated durable bindings table preserves exact scope, insert-if-absent first-winner semantics and the existing commit/cancellation boundary; ordinary cache TTL, eviction and cleanup do not remove bindings. Reads still validate identity, manifest and artifact bytes. A legacy `media-bindings.sqlite` or any of its SQLite sidecars blocks admission before a new database is opened; all such files remain untouched. This unmerged schema has no automatic migration: a trusted migration must first safely admit and validate every legacy scoped record and referenced artifact, copy all valid records without replacing existing winners, verify the copy, and only then archive the legacy database and sidecars. Until that migration is available, an operator must preserve these files and admission fails closed.

M0 remains incomplete: crash and ambiguous-commit orphan reconciliation and cross-process catalog verification remain open. Fresh database admission on macOS also inherits the existing cache seed publication limitations and fails closed where the underlying filesystem cannot establish durability. M1 still needs catalog failure coverage, expiry and playback decisions; the remaining provider and media routes are unchanged.

Verification: locked offline memory binding reopen and owner-isolation test passed (exit 0, `target/media-admission-verification/memory-identity-final.log`); final-source custody tests passed 4/4 and catalog reopen passed 1/1 (exit 0, `target/d20-media-admitted-binding-verification/custody-source-final.log` and `catalog-source-final.log`). Strict memory Clippy and touched Rust line checks passed (exit 0, `memory-clippy-source-final.log` and `lines.log` in that directory). Combined strict memory/server Clippy failed on unrelated adapter persona memory warnings (exit 101, `clippy-source-final.log`).

### Session: 2026-12-01 — local provider wiring (partial)

Added host-configured command and Apple transports, pinned executable descriptors, bounded command stdout, and private Apple staging retained when shutdown is unverified. Synthetic catalog dispatch exercises both providers; direct transport tests cover unverified shutdown. Actual Apple `say` compatibility with descriptor-based launch and output remains unverified under the no-real-process constraint. Audio Segments and Video Frames remain follow-up work. M2 remains in progress pending production platform verification and any issues found by final checks.

Verification: independent locked offline synthetic catalog, transport and custody checks each passed one test, strict server library/test Clippy passed, and all touched Rust files were below 1,000 lines. Each exited 0; complete logs are `target/local-provider-verification/catalog-test.log`, `transport-test.log`, `custody-test.log`, `server-clippy-final.log`, and `loc.log` in that directory.

### Session: 2026-12-01 — Audio Segments M4 planned

**Design Reference**: Completed d20-media-production-opus design, Route 2 and M4; existing M0 custody, M2 process admission, and M3 media logic.

- [ ] Admit the exact host-pinned input and host-configured probe and encoder; bound process I/O and retain custody through verified teardown. Disposition: pinned tool admission uses the synthetic catalog checkpoint `target/d25-cleanup/coordinator-server-graphql-rerun.log`; real container tools are IMPL-07 and custody residuals IMPL-11 P6C-D5.
- [ ] Apply deterministic segment and silence policies and publish verified outputs through host custody. Disposition: segment policy residuals are deferred to IMPL-11 P6C-D5; synthetic catalog checkpoint `target/d25-cleanup/coordinator-server-graphql-rerun.log`.
- [ ] Exercise authenticated catalog execution with invented audio and a host-approved fake tool, including failure and cancellation. Disposition: cancellation and failure coverage beyond the synthetic catalog checkpoint `target/d25-cleanup/coordinator-server-graphql-rerun.log` is IMPL-11 P6C-D5.
- [ ] Run focused locked offline tests and strict lint, record complete logs and touched-file line counts. Disposition: focused historical tests `target/m4-final-verification/silence-tests.log`; final strict lint passed P6C-12 `clippy.log`; remaining acceptance is IMPL-11 P6C-D5.

M4 remains incomplete. Added a bounded parser for `silencedetect` diagnostics with pairing, finite-number and size/count validation; the route remains disabled. A pipe-only ffprobe/ffmpeg experiment avoided nested file access but ffprobe did not report a duration for the invented nonseekable WAV input. A safe seekable input strategy and atomic multi-artifact authority/publication are needed before enabling dispatch; cache reuse and authenticated catalog success/failure/cancellation must then be verified. Parser tests passed before subsequent concurrent workspace changes (exit 0, `target/m4-audio-verification/silence-test.log`); a final retry failed on a concurrent missing SQLite module (exit 101, `target/m4-audio-verification/silence-final-retry.log`). Pipe experiment exited 0 (`target/m4-audio-verification/pipe-smoke.log`).

Final retained-source verification: focused locked offline silence tests passed 2/2 (exit 0, `target/m4-final-verification/silence-tests.log`). Strict server library/test Clippy exited 101 on existing `logic.rs:61` and `logic.rs:137` collapsible-if warnings (`target/m4-final-verification/server-clippy.log`). The temporary prototype's catalog test does not verify the retained source.

### Session: 2026-12-01 — server regression and Apple platform smoke

The real opt-in Apple catalog smoke failed on macOS. The installed `say` executable could not launch from its retained descriptor, and WAV output through a descriptor failed. A local diagnostic with synthetic text and a named temporary WAV succeeded. The production smoke remains open pending the Apple custody design review. Logs are under `target/apple-say-smoke-verification/`.

The native smoke uses the test harness opt-in flag. Run `mise exec -- cargo test --locked --offline -p noko-server --lib apple_say_offline_catalog_smoke -- --ignored` on macOS with the installed Fred voice. Ordinary runs skip it.

The independent native smoke passed once the macOS transport used the fixed system executable and private named output stage. The test verified and published the synthetic WAV through the production catalog. The workspace architecture suite also passed 28/28. Logs are `target/apple-say-smoke-verification/independent-native.log` and `target/p6-current-archtest-smoke-gate.log`.

The repeat on the retained Apple implementation passed the one explicitly selected smoke and all 71 default server library tests. The default run skipped the one native smoke. Logs are `target/apple-say-fix-verification/final-independent-smoke.log` and `target/apple-say-fix-verification/final-independent-lib.log`. Non-macOS rejection still needs native verification. The Apple speech daemon remains outside process-group custody, and the separately configured command provider's descriptor launch remains unverified on macOS.

Fixed both media logic lint failures. Locked offline strict Clippy passed for the server library and tests, all six focused media tests passed, and the server library suite passed 64/64 with the real Apple smoke disabled. Logs are `target/m4-final-verification/server-clippy-retry.log`, `target/m4-final-verification/media-logic-nextest.log`, and `target/p6-server-lib-current.log`.

### M2-fix: Apple `say` named stage

- [x] Admit the fixed macOS system binary at composition and recheck its identity, ownership, permissions and read-only mount before launch.
- [x] Use a private pinned named stage, bounded no-follow output admission and lifecycle custody; reject Apple grants on non-macOS.
- [x] Exercise the real offline Fred smoke, synthetic catalog and negative custody cases; retain generic command behavior.
- [x] Non-macOS Apple grant rejection passed (`target/IMPL-06/p6-closeout/P6C-09d/apple-rejections.log`, exit 0); combined final-source gate remains P6C-12.

### Session: 2026-12-01 — Apple `say` production fix

The macOS provider launches the fixed `/usr/bin/say` with output directed to a host-created private named stage. It rechecks the system executable and ancestors, admits only a bounded regular single-link WAV owned by the effective user, and retains stage custody until shutdown is verified. The generic command provider retains its existing descriptor-based execution.

The offline Fred diagnostic, real catalog smoke, focused custody tests, synthetic catalog, serial fsafe suite and scoped server/fsafe Clippy passed (exit 0; `target/apple-say-fix-verification/diagnostic.log`, `smoke.log`, `local-final.log`, `catalog-final.log`, `fsafe-serial.log`, and `clippy.log`). The local tests and Clippy preceded the final catalog fixture-only edit. The first catalog run failed on the old descriptor fixture and was corrected; the initial parallel fsafe suite failed a descriptor-count assertion but passed serially. A final local retry exited 101 because concurrent manifest changes made Cargo.lock inconsistent (`local-source-final.log`); no lockfile was changed for this task. All touched Rust files were below 1,000 lines (`lines.log`).

Residuals: `say` uses the system speech synthesis daemon outside the process group; it returns audio buffers while `say` writes the stage, and output admission remains required. Generic command execution through a descriptor remains incompatible with macOS executable launch and requires a separate trust design. Non-macOS Apple grants are explicitly rejected and a platform-gated test exists, but no non-macOS build or runtime test was performed in this session. Disk space and the concurrent lock mismatch prevented additional final-source verification.

### Session: 2026-12-01 — seekable tools and atomic batch verification

Tool admission now checks pinned executable identity and capabilities. Staged input provides freshly opened bounded read-only descriptors whose seek offsets are independent. Atomic batch tests cover competing writers, reopen, tampering, malformed references, pre-commit cancellation, cleanup, and ambiguous commit retention.

All 29 focused media library tests passed together on the retained source, including the four batch tests that failed in the earlier combined server and GraphQL run. Evidence is `target/p6-current-media-regressions.log`. Audio Segments and Video Frames still need catalog integration and processing-custody verification. The installed Homebrew binaries remain usable for synthetic platform diagnostics. Production tool admission requires a protected installation.

### Session: 2026-12-01 — Audio Segments production route

Implemented asynchronous tool capability admission, authenticated staged input, bounded normalization and deterministic silence-aware cuts, atomic batch publication and durable cache lookup. The catalog binds node-specific attachments and projects verified batch artifacts. Synthetic catalog coverage exercises success, reopen, tampering, cross-node rejection, failure and cancellation. Reopened drivers repeat capability admission before a cache hit; they do not rerun media processing.

Focused locked offline media tests passed 31/31 (exit 0; one test reported leaky) and strict server library/test Clippy passed (exit 0). Complete logs: `target/m4-batch-verification/audio-retained-nextest.log`, `target/m4-batch-verification/audio-retained-clippy.log`, and `target/m4-batch-verification/audio-catalog-final.log`. Touched Rust files are under 1,000 lines (`target/m4-batch-verification/audio-lines.log`). Real FFmpeg execution was outside this session's scope.

A diagnostic rerun passed 31/31 without a leaky designation (exit 0; `target/m4-batch-verification/audio-leak-diagnostic.log`). The original quiet log does not identify the test reported leaky.

### Session: 2026-12-01 — Video Frames S7

Implemented the Video Frames catalog route using staged, hash-verified input, bounded admitted tools, deterministic grayscale sampling and atomic durable batch publication. Synthetic catalog coverage exercises invented frames, cancellation cleanup, empty video, and cache reopen without child processes. Capability admission occurs before processing on cache misses; cache hits recheck tool identities and authenticate the stored batch. Individual blocking filesystem operations during input staging cannot be preempted, though cancellation and deadlines are checked between copy operations. Final verification and any remaining limitations are recorded in the session result.

Verification: before the final test-only additions, 48 scoped builtin tests and strict server Clippy passed (exit 0; `target/video-frames-independent-verification/final-tests-2.log`, `target/video-frames-independent-verification/final-clippy.log`). The final-source reruns failed before testing because concurrent `noko-store-sqlite` changes reference a missing `git_lineage` module (exit 101; `target/video-frames-independent-verification/final-tests-3.log`, `target/video-frames-independent-verification/final-clippy-2.log`). New retry, frame-drop and carry-forward assertions remain unverified.

### 2026-12-02 — closeout disposition

M0/M1 delivered scope is evidenced by `target/IMPL-06/p6-closeout/P6C-08b/tests.log` and P6C-15. Remaining expiry, playback, durability, cancel-after-attempt-file custody and distinct VoiceVox credential error are deferred to IMPL-11 (P6C-D5). VoiceVox credentials are rejected at grant validation. Identical requests may reuse content-addressed custody across nodes. The real ffmpeg/ffprobe path is deferred to a pinned container in IMPL-07 (`target/IMPL-06/p7-ffmpeg-container-design`); host-binary admission remains fail-closed. P6C-09d non-root FFmpeg smoke passed (`target/IMPL-06/p6-closeout/P6C-09d/ffmpeg-smoke-nonroot.log`, exit 0); root admission refused by policy. Historical unchecked milestone bullets remain subject to these dispositions and the P6C-12 gate.

Final Apple Container bind-time rejection evidence: `target/IMPL-06/p6-closeout/P6C-17/apple-container-guest.log` and P6C-17b; Apple Say rejection is in P6C-09d `apple-rejections.log`.

### Session: 2026-12-04 — IMPL-11 media durability

**Status**: In Progress. The proposed lifecycle and recovery contract is recorded in `design-docs/specs/design-media-durability.md` pending owner ratification. Probe-cache persistence and the cancellation fault boundary are implemented; request expiry is distinguished from artifact retention. VoiceVox credential classification remains open. Expiry and orphan recovery require an enumerable, conditionally removable authority and a journal coordinated with publication; the existing binding interface does not supply those operations. No uncoordinated destructive sweep should be used as a substitute.

- [ ] Implement and verify durable probe-cache admission and digest eviction.
- [x] Verify cancellation after attempt write and quarantine.
- [ ] Return and verify distinct VoiceVox credential errors.
- [ ] Implement and verify coordinated expiry, playback and orphan recovery once the required authority contract is available.
- [ ] Run focused checks and parity scenarios and record final evidence.
