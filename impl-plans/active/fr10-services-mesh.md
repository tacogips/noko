# Final Review 1.0: Mesh (`noko-mesh`) Implementation Plan

**Status**: In Progress
**Plan ID**: `fr10-services-mesh`
**Wave**: 1
**Design Reference**: `design-docs/specs/design-final-review-1-0.md` (§3.2 `FR-06`)
**Created**: 2026-12-10
**Last Updated**: 2026-12-10

## 1. Intent, Context, and Non-Goals

Repair all confirmed `noko-mesh` correctness, timeout, concurrency, staging-budget, and result-delivery defects under `FR-06`, while splitting near-limit files (`node.rs` at 986 lines, `transport.rs` at 944 lines) so every touched `.rs` file stays strictly `< 1000` lines:
1. Percent-encode IPv6 `SocketAddr`s in `TailscaleLocalApiResolver::lookup`.
2. Bound `MeshConnection::notify` and `ArtifactWriter::finish` stream open/write/shutdown operations with `tokio::time::timeout`.
3. Replace `MainDelegateAdapter`'s async staging mutex (previously held across network I/O and `commit_result.await`) with a synchronous `std::sync::Mutex<ArtifactStaging>` (never held across `.await`, preserving `Send`) enforcing strict aggregate byte/key budgets, zero-extra-copy exact verified artifact replay for `MeshSubOutboxTransport` retries, unlocked result checkout with ref-counted `consumer_refs`, and `CommitOutcome` separation of durable commit confirmation from fallible post-commit `scheduler.release`.

### Non-Goals & Guardrails
- Do NOT modify `Cargo.toml`, `Cargo.lock`, `.gitleaks.toml`, `.cargo/audit.toml`, `deny.toml`, `formal/**`, `testdata/parity/**`, or `impl-plans/records/p7-decisions.md`.
- Do NOT alter `MeshLimits::default()` production caps (256 MiB / 64 entries / 300s TTL), wire framing/ack compatibility, or durable fence semantics (`self.outputs.lock().await` + `self.result_lock.lock().await` + `TransactionBehavior::Immediate`).
- Keep every touched `.rs` file strictly `< 1000` lines. Zero `std::env` reads in `noko-mesh`.

## 2. Ownership and Dependencies

- **Depends On**: None (Wave 1)
- **Dependents**: `fr10-final-review-evidence`
- **Write Paths**:
  - `impl-plans/active/fr10-services-mesh.md`
  - `crates/services/noko-mesh/src/identity.rs`
  - `crates/services/noko-mesh/src/transport.rs`
  - `crates/services/noko-mesh/src/transport_artifact.rs`
  - `crates/services/noko-mesh/src/node.rs`
  - `crates/services/noko-mesh/src/node/artifact_wait.rs`
  - `crates/services/noko-mesh/src/node/artifact_staging.rs`
  - `crates/services/noko-mesh/src/delegate_main.rs`
  - `crates/services/noko-mesh/tests/identity.rs`
  - `crates/services/noko-mesh/tests/transport.rs`
  - `crates/services/noko-mesh/tests/node_loopback.rs`
  - `crates/services/noko-mesh/tests/node_loopback/delegation.rs`
  - `crates/services/noko-mesh/tests/delegate_main.rs`
  - `src/composition/mesh.rs`
  - `tests/mesh_e2e.rs`
- **Shared Paths**: None

## 3. Tasks and Contracts

| Task | Finding | Deliverables | Status |
|---|---|---|---|
| T1 | `FR-06` (IPv6 whois) | `crates/services/noko-mesh/src/identity.rs`, `tests/identity.rs` | IMPLEMENTED |
| T2 | `FR-06` (timeouts & split) | `crates/services/noko-mesh/src/transport.rs`, `src/transport_artifact.rs`, `tests/transport.rs` | IMPLEMENTED |
| T3 | `FR-06` (commit/release split) | `crates/services/noko-mesh/src/delegate_main.rs`, `tests/delegate_main.rs` | IMPLEMENTED |
| T4 | `FR-06` (staging, exact replay, finalize & split) | `crates/services/noko-mesh/src/node.rs`, `src/node/artifact_wait.rs`, `src/node/artifact_staging.rs`, `tests/node_loopback.rs` | IMPLEMENTED |

### T1: Percent-Encode IPv6 Whois Query (`identity.rs`)
- **Target**: `crates/services/noko-mesh/src/identity.rs:68-73`, `tests/identity.rs`
- **Key points & pitfalls**:
  - `crates/services/noko-mesh/Cargo.toml` has **neither** `url` nor `form_urlencoded` — do **NOT** edit `Cargo.toml` or `Cargo.lock`.
  - Implement a small zero-dependency RFC 3986 percent-encoding helper directly in `crates/services/noko-mesh/src/identity.rs` that preserves ASCII unreserved bytes (`[A-Za-z0-9._~-]`) and encodes all other bytes as uppercase `%XX` hex (so `[` -> `%5B`, `]` -> `%5D`, `:` -> `%3A`) when constructing `/localapi/v0/whois?addr=...`.
- **Tests (`tests/identity.rs`)**:
  - Mock Unix-socket LocalAPI server receiving lookup for `[fd7a:115c:a1e0::1]:9000` -> valid HTTP URI with percent-encoded brackets, resolves cleanly.

### T2: Bound `MeshConnection::notify` and `ArtifactWriter::finish` + Split `transport.rs`
- **Target**: `crates/services/noko-mesh/src/transport.rs:270-291, 609-620`, new `crates/services/noko-mesh/src/transport_artifact.rs`, `tests/transport.rs`
- **Key points & pitfalls**:
  - Extract `ArtifactWriter` into `crates/services/noko-mesh/src/transport_artifact.rs` and include it from `crates/services/noko-mesh/src/transport.rs` using `#[path = "transport_artifact.rs"] mod transport_artifact;` (matching the existing `#[path = "transport_driver_tests.rs"]` pattern at `transport.rs:943`; do NOT use bare `mod transport_artifact;` which looks for `src/transport/transport_artifact.rs`) so `transport.rs` stays well below 1000 lines without touching `src/lib.rs`.
  - Wrap `open_stream`, `write_all`, and `shutdown` in `MeshConnection::notify` (`control_write_timeout`) and `ArtifactWriter::finish` (`handler_timeout`) with `tokio::time::timeout`, ensuring `PriorityGate` permits are dropped on timeout/error.
- **Tests (`tests/transport.rs`)**:
  - Stalled peer refusing to drain stream -> `notify` and `ArtifactWriter::finish` fail with `TimedOut` within bounded time and release permits so subsequent traffic succeeds.

### T3: Separate Durable Commit Outcome from Fallible `scheduler.release` (`delegate_main.rs`)
- **Target**: `crates/services/noko-mesh/src/delegate_main.rs:448-517`, `tests/delegate_main.rs`
- **Contract**:
```rust
#[derive(Debug)]
pub struct CommitOutcome {
    pub ack: crate::rpc::ResultAck,
    pub committed_now: bool,
    pub release_error: Option<noko_orchestrator::launcher::RemoteError>,
}

impl MainDelegator {
    pub async fn commit_result_detailed(
        &self,
        session: &InboundSession<'_>,
        epoch: u64,
        patch: Option<&std::path::Path>,
        header: &crate::framing::ArtifactHeader,
        bytes: &[u8],
        topic: &noko_tasks::TopicId,
        receipt: noko_orchestrator::receipt::DroneCompletionReceipt,
        outputs: &mut noko_orchestrator::output_ref::OutputStore,
    ) -> Result<CommitOutcome, noko_orchestrator::launcher::RemoteError>;
}
```
- **Key points & pitfalls**:
  - Keep existing `MainDelegator::commit_result(...) -> Result<ResultAck, RemoteError>` delegating to `commit_result_detailed` and returning `Err(err)` whenever `outcome.release_error` is `Some(err)` (100% preserving public and wire semantics).
  - Pre-commit errors (validation, fence mismatch, patch import, SQLite transaction failure) return `Err(_)`.
  - If `TransactionBehavior::Immediate` transitions `main_fences` to `'terminal'`, `committed_now = true` and `ack = ResultAck::Committed`; if already `MainFencePhase::Terminal`, `committed_now = false` and `ack = ResultAck::Duplicate`.
  - Drop `self.fences` lock before calling `self.scheduler.release(node, &task)`, capturing any failure in `release_error: Some(...)` while STILL returning `Ok(CommitOutcome { ack, committed_now, release_error })`.

### T4: Synchronous `ArtifactStaging`, Zero-Extra-Copy Exact Replay, and Unlocked `DroneResult` (`node.rs`, `node/artifact_staging.rs`, `node/artifact_wait.rs`)
- **Target**: `crates/services/noko-mesh/src/node.rs:254-316, 421-480`, `src/node/artifact_wait.rs`, new `src/node/artifact_staging.rs`, `tests/node_loopback.rs`
- **Contract** (`node/artifact_staging.rs`):
  - `ArtifactStaging` guarded by `Arc<std::sync::Mutex<ArtifactStaging>>` (NEVER held across `.await`), with configurable `max_artifact_bytes: u64` (defaulting to `MeshLimits::default().max_artifact_bytes`, injectable in tests).
  - Tracks:
    - `staged: HashMap<ArtifactKey, StagedEntry>` where `StagedEntry { entry_id: u64, header: ArtifactHeader, bytes: Arc<Vec<u8>>, inserted_at: Instant }`
    - `in_flight: HashMap<ArtifactKey, u64>` (reserved bytes; `0` for exact verified replay)
    - `consumer_refs: HashMap<u64, ConsumerRef>` (`bytes: usize`, `count: usize`, `detached: bool`) + `detached_consumer_bytes: u64`
- **Key points & pitfalls**:
  1. **Admission under short lock**: expire entries `elapsed >= 300s` (marking any with `consumer_refs` as `detached` so bytes move to `detached_consumer_bytes`); reject duplicate concurrent `in_flight` for the same `key`.
     - If `staged.get(&key)` has `existing.header == header` (**exact verified replay**): reserve `in_flight[key] = 0`, clone `(existing.entry_id, Arc::clone(&existing.bytes))`, increment `consumer_refs[existing.entry_id]`, attach RAII `Drop` guard. Do NOT reserve a second payload copy!
     - Otherwise (**new key or different header**): check distinct keys across `staged ∪ in_flight` plus `1` if new (`<= 64`) and **`staged_bytes + in_flight_bytes + detached_consumer_bytes + header.byte_len <= max_artifact_bytes`** (NEVER subtract `old_staged_bytes_for_key` while the old entry remains retained); insert `in_flight[key] = header.byte_len` with RAII `Drop` guard.
  2. **Unlocked I/O + integrity verification**: release mutex BEFORE reading!
     - Exact replay: stream inbound `artifact` into fixed 64 KiB scratch buffer under `handler_timeout`, feeding `ring::digest::Context::new(&SHA256)`, enforcing exact `header.byte_len`, rejecting trailing bytes via 1-byte probe, and verifying computed SHA-256 + header invariants match `header`. On failure/timeout/cancel, RAII guard clears `in_flight` and drops pin, leaving prior `staged[key]` intact.
     - New/different artifact: chunked read (64 KiB buffer growing `Vec<u8>` up to `header.byte_len`) under `handler_timeout`, reject trailing bytes, run `verify_result_artifact(...)`.
  3. **Atomic commit under short lock**: remove `in_flight[key]`:
     - Exact replay: if `staged[key]` still has `pinned_entry_id`, refresh `inserted_at`; if evicted/removed during streaming, restore `(pinned_entry_id, header, pinned_bytes, Instant::now())` into `staged[key]` (moving bytes from `detached_consumer_bytes` back to `staged_bytes`, zero net byte change); drop replay pin & disarm guard.
     - New/different: insert `(next_entry_id, header, Arc::new(bytes), Instant::now())` (marking replaced `entry_id` detached if `consumer_refs` active), disarm guard.
  4. **Unlocked `DroneResult` consumption (`artifact_wait.rs` + `node.rs:421-480`)**:
     - `artifact_wait::wait_for_output` polls the synchronous mutex in short lock-check-drop steps (10ms sleep while unlocked, up to 2s), validates `msg.output` (and `msg.patch`), clones `Arc<Vec<u8>>` + headers, increments `consumer_refs` with RAII consumer `Drop` guard, and **releases the mutex BEFORE `stage_result_patch` and `commit_result_detailed(...).await`**.
     - Call `self.signals.send(...)` **if and only if `outcome.committed_now`**, **BEFORE** checking `outcome.release_error`.
     - If `stage_result_patch` or `commit_result_detailed` returned `Err(_)` (pre-commit failure) OR `outcome.release_error.is_some()` (post-commit release failure): keep `staged` entries intact, drop consumer guard, return `Err(invalid())`.
     - Only when `outcome.release_error.is_none()` (for `Committed` or `Duplicate`): re-acquire short lock, remove `&key` (and `&patch_key`) ONLY if `staged[k].entry_id == consumed_entry_id`, drop consumer guard, return `serde_json::to_value(outcome.ack)`.
- **Tests (`tests/node_loopback.rs` & `tests/delegate_main.rs`)**:
  - (a) Two admissible concurrent uploads progress independently (slow Peer A does not block Peer B upload or `DroneResult`).
  - (b) Over-budget admission: two uploads individually fitting but together exceeding `max_artifact_bytes` (or > 64 entries) reject the second before accumulating payload.
  - (c) Full-budget same-key replacement with **different** header rejected at admission; admissible replacement failing mid-stream releases `in_flight` and preserves prior verified entry; same-header replay with corrupted bytes/length rejected without corrupting prior verified entry.
  - (d) Paused commit leaves staging available: pause Peer A inside `commit_result_detailed` (holding downstream `outputs`/`result_lock`); Peer A bytes stay charged, Peer B uploads into `staged` and reaches finalization without blocking on staging mutex, then completes after Peer A clears.
  - (e) Overlapping same-attempt & retry matrix:
    - (i) Overlapping Call 1 + Call 2 for same attempt -> one `Committed`, one `Duplicate`, exactly 1 terminal `DroneSignal::Event`, 0 leaked refs.
    - (ii) Pre-commit failure -> 0 terminal signals, staged intact, retry succeeds with 1 terminal signal.
    - (iii) Post-commit `scheduler.release` one-time failure retried via **`MeshSubOutboxTransport::result`** with `output + patch <= cap < output + 2 * patch` -> first call errors on wire yet sends 1 terminal signal; retry succeeds via zero-extra-copy exact verified replay within cap, reaches `DroneResult`, returns `Duplicate`, clears reservation & outbox entry, cleans `staged`, sends 0 extra terminal signals.
    - (iv) Conditional cleanup removes only the exact consumed `entry_id` without deleting a newer replacement.

## 4. Verification Commands and Evidence

Record focused red/green runs (exact command + `EXIT_STATUS`) under `target/IMPL-07/evidence/FINAL-REVIEW/fr10-services-mesh.log`:
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --locked --offline -p noko-mesh --test identity --test transport --test node_loopback --test delegate_main` -> must exit `0`.
- `wc -l crates/services/noko-mesh/src/node.rs crates/services/noko-mesh/src/node/artifact_staging.rs crates/services/noko-mesh/src/node/artifact_wait.rs crates/services/noko-mesh/src/transport.rs crates/services/noko-mesh/src/transport_artifact.rs crates/services/noko-mesh/src/delegate_main.rs src/composition/mesh.rs` -> every file strictly `< 1000` lines.
- `mise exec -- rustfmt --edition 2024 --check crates/services/noko-mesh/src/identity.rs crates/services/noko-mesh/src/transport.rs crates/services/noko-mesh/src/transport_artifact.rs crates/services/noko-mesh/src/node.rs crates/services/noko-mesh/src/node/artifact_wait.rs crates/services/noko-mesh/src/node/artifact_staging.rs crates/services/noko-mesh/src/delegate_main.rs crates/services/noko-mesh/tests/identity.rs crates/services/noko-mesh/tests/transport.rs crates/services/noko-mesh/tests/node_loopback.rs crates/services/noko-mesh/tests/node_loopback/delegation.rs crates/services/noko-mesh/tests/delegate_main.rs src/composition/mesh.rs tests/mesh_e2e.rs` -> must exit `0`.

## Amendment 2026-12-10 (blocked-wave-scope-or-contract, round 1)
- **Decision**:
  1. Authorized exact extra `MainDelegateAdapter` construction paths in `writePaths`: `crates/services/noko-mesh/tests/node_loopback/delegation.rs`, `src/composition/mesh.rs` (currently 984 lines — keep the 1-line `result_artifacts` constructor update at `<= 984` lines, strictly `< 1000`), and `tests/mesh_e2e.rs`. None of these paths are owned by any other plan.
  2. Keep Wave 1 focused `nextest` scoped to `-p noko-mesh` (do NOT run `-p noko` in Wave 1 because Wave 1 `fr10-services-graphql-server-core` updates `noko-graphql` view trait signatures consumed by Wave 2 `fr10-cli-serve-and-auth`; `tests/mesh_e2e.rs` is verified in Wave 4 full workspace nextest).
  3. Amended standalone `rustfmt --check` to include `--edition 2024` and the three newly authorized files.
- **Resume**: Retain existing T1–T3 edits, ensure `CommitOutcome` derives `Debug` and `ArtifactWriter::finish` permit acquisition is inside the handler timeout, complete T4 + constructor updates across all three newly authorized files, and run all required checks.

## 5. Completion Criteria

- [ ] `T1`..`T4` implemented with red-before/green-after regression tests covering every bullet `(a)`–`(e)`.
- [x] `node.rs`, `transport.rs`, and all new submodules strictly `< 1000` lines.
- [x] Focused `nextest` and `rustfmt --check` exit `0` and logs recorded under `target/IMPL-07/evidence/FINAL-REVIEW/`.
- [x] Progress log updated below.

## 6. Progress Log

- 2026-12-10: T1 IPv6 whois regression reproduced (1 failed, exit 100; `tmp/fr10-noko-1-0-final-review/fr10-services-mesh/red-identity.log`) and RFC 3986 encoding implemented; green verification pending. T2 stream timeouts and extraction, and T3 detailed commit outcome, are partially implemented without required regression coverage or verification. T4 remains unimplemented: replacing the publicly constructed async staging mutex requires coordinated changes to `src/composition/mesh.rs`, `tests/mesh_e2e.rs`, and `crates/services/noko-mesh/tests/node_loopback/delegation.rs`, none of which is in this plan's write paths. Resume after amending ownership/write scope for these constructors; retain all existing edits, then finish T2–T4 and run the assigned checks.

- 2026-12-10 (continued): Implemented bounded synchronous artifact staging, verified replay, consumer pins and conditional cleanup, split durable commit from release, bounded stream operations, and updated adapter constructors. Focused nextest passed 60 tests and library nextest passed 15; rustfmt and line counts passed (complete logs in `tmp/fr10-noko-1-0-final-review/fr10-services-mesh/` and `target/IMPL-07/evidence/FINAL-REVIEW/fr10-services-mesh.log`). Coverage and red-before evidence remain incomplete for independent uploads, midstream failed replacement, paused commit progress, and the full regression matrix. Formal reviews and workflow finalization remain pending.

- 2026-12-10 (continued): Added slow-upload independence, interrupted replacement preservation, and paused-result staging regressions. Latest focused nextest passed 59, library nextest passed 18, and scoped rustfmt and file-size checks passed (see `nextest-final-05.log`, `nextest-lib-final-05.log`, `rustfmt-final-05.log`, and `wc-final-05.log` under `tmp/fr10-noko-1-0-final-review/fr10-services-mesh/`). The paused-result test blocks before entering `commit_result_detailed`, so an internal paused-commit regression remains. Red-before evidence remains absent for new regressions except IPv6; baseline execution requires an authorized mechanism that does not overwrite shared source.

## Architect Directive D-FINAL-REVIEW-REDBEFORE (2026-12-10 23:30)
Red-before evidence uses the read-only baseline worktree target/IMPL-07/tmp/final-review/baseline-8630375 (HEAD 8630375), as described in the dispatch manifest reviewContext.designDecisionsAndRationale. Never revert shared-tree source. Missing red-before evidence is a recorded residual, never a blocker. Green-after on the shared tree remains mandatory.

- 2026-12-10 (verification continuation): Focused nextest passed 59 tests, library nextest passed 18, and scoped rustfmt and line-count checks passed on the shared tree; logs are in `tmp/fr10-noko-1-0-final-review/fr10-services-mesh/` (`nextest-agent-20261210-retry.log`, `nextest-lib-current-06.log`, `rustfmt-current-06.log`, `wc-current-06.log`). A stalled `notify` regression and a regression paused inside `commit_result_detailed` remain to be implemented and verified. These results are from a moving shared tree, not final integration verification.

- 2026-12-10 (continuation 07): Added a stalled-peer notification timeout and recovery regression and an importer pause inside `commit_result_detailed` that verifies retained-byte charging and another artifact's admission and staging. Focused nextest passed 61 tests, including both new tests; scoped rustfmt and line counts passed. Logs are in `tmp/fr10-noko-1-0-final-review/fr10-services-mesh/` and appended to `target/IMPL-07/evidence/FINAL-REVIEW/fr10-services-mesh.log`. The paused-commit test does not yet demonstrate a second `DroneResult` reaching finalization during the pause; that part of T4(d) remains open. Results are from the moving shared tree.

- 2026-12-10 (continuation 08): Extended the paused-commit test with a second valid drone, fence, staged output, and `DroneResult`. The second handler is polled while the first holds the outputs lock, then commits after release. Focused nextest passed 61 tests, library nextest passed 18, and scoped rustfmt and line-count checks passed. Complete logs are in `tmp/fr10-noko-1-0-final-review/fr10-services-mesh/` and appended to `target/IMPL-07/evidence/FINAL-REVIEW/fr10-services-mesh.log`. The combined red-before criterion remains unchecked because baseline evidence beyond IPv6 is missing, a residual under the architect directive; formal reviews remain pending. Results are from the moving shared tree.

- 2026-12-11 (test-integrity revision): TI-FR06-01 adds an injected import failure and successful adapter retry with signal and staging-budget assertions. TI-FR06-02 seeds and verifies deletion of the actual retry reservation and checks the empty staging budget. TI-FR06-03 adds deterministic admission, zero-read rejection, replay length, real replacement cleanup, and consumer-budget assertions. Focused nextest passed 62 tests, library nextest passed 18, the reservation retry test passed, and scoped rustfmt and file-size checks passed. Complete `*-ti-*.log` evidence is under `tmp/fr10-noko-1-0-final-review/fr10-services-mesh/` and appended to `target/IMPL-07/evidence/FINAL-REVIEW/fr10-services-mesh.log`. Independent re-review remains pending; results are from the moving shared tree.

- 2026-12-11 (adversarial revision AR-FR06-01): Reproduced three denied `collapsible_if` diagnostics (Clippy exit 101), then replaced the nested conditions in `ArtifactStaging::detach`, `cleanup`, and replay restoration with equivalent let-chains. Scoped Clippy, focused nextest (62 passed), library nextest (18 passed), rustfmt, line counts, and no-`std::env` check passed. Complete `*-ar-*.log` evidence is under `tmp/fr10-noko-1-0-final-review/fr10-services-mesh/` and appended to `target/IMPL-07/evidence/FINAL-REVIEW/fr10-services-mesh.log`. Independent re-review remains pending; results are from the moving shared tree.

## Architect Directive D-FINAL-REVIEW-CARGO-HOME (2026-12-11 01:10)
When a verification command isolates HOME, export CARGO_HOME=/Users/taco/.cargo and RUSTUP_HOME=/Users/taco/.rustup BEFORE changing HOME, or set HOME and NOKO_STATE_DIR only on the noko/plugin process under test (as the integration tests already do). Cargo must keep using the real offline registry. Missing offline dependencies under an isolated HOME is not a blocker. Nextest now kills hung tests after 10 minutes (D-NEXTEST-HANG-GUARD); treat a killed test as a defect to fix.
