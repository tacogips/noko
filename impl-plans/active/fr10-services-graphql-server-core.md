# Final Review 1.0: Services (`noko-store-sqlite`, `noko-graphql`, `noko-server`) Implementation Plan

**Status**: In Progress
**Plan ID**: `fr10-services-graphql-server-core`
**Wave**: 1
**Design Reference**: `design-docs/specs/design-final-review-1-0.md` (§2.1 `CR-01`; §3.1 `FR-01`; §3.2 `FR-08`; §3.3 `FR-16`, `FR-19`)
**Created**: 2026-12-10
**Last Updated**: 2026-12-10

## 1. Intent, Context, and Non-Goals

Implement the service-layer and SQLite-layer contracts required by security, concurrency, and probe repairs (consumed by Wave 2 `fr10-cli-serve-and-auth`):
1. **`CR-01` (`noko-server`)**: Recheck `!cancel.is_cancelled()` and `GitCommitAuthority::recheck_before_mutation` inside `LocalPushPort::push` immediately before executing `git push --porcelain`.
2. **`FR-19(b)` (`noko-server`)**: Recover from transient `accept()` errors and `EMFILE`/`ENFILE` in TCP and Unix listeners instead of tearing down the server.
3. **`FR-08` server side (`noko-server`)**: Add loopback-only `probe_token` authentication (`Scope::Read`, non-admin `id = "local-probe"`, constant-time verification, strictly requiring `peer.ip().is_loopback()`) and loopback `Host` authority alias admission for wildcard binds (`0.0.0.0` -> `127.0.0.1:<port>`, `::` -> `[::1]:<port>`) on `HttpApplication`, keeping `anonymous_scope: None`.
4. **`FR-01` store & GraphQL contract (`noko-store-sqlite`, `noko-graphql`)**: Pass explicit `SessionViewScope { owner, allow_all_owners }` from authenticated `ExecutionPrincipal` into `SessionListSource::list`, `SessionViewSource::view`, and `LoopViewSource::view`; expose a host-wide per-session owner+admission read helper in `noko-store-sqlite/src/session.rs` so Admin/locally trusted loop views resolve each session's own persisted owner and admission without failing on mixed-owner rows.
5. **`FR-16` (`noko-store-sqlite`, `noko-graphql`, `noko-server`)**: Enforce SQLite persisted owner metadata in `db::list` BEFORE `ORDER BY id LIMIT ?`, in `Adapter::load`, and atomically inside `Adapter::compare_write`'s `immediate_transaction` for protected routine mutations.

### Non-Goals & Guardrails
- Do NOT modify `src/**` or `tests/cli_*` (owned by Wave 2 `fr10-cli-serve-and-auth`). Note: Wave 1 verification scopes strictly to `-p noko-store-sqlite -p noko-graphql -p noko-server` (none of which depend on the root `noko` crate).
- Do NOT modify `Cargo.toml`, `Cargo.lock`, `.gitleaks.toml`, `.cargo/audit.toml`, `deny.toml`, `formal/**`, `testdata/parity/**`, or `impl-plans/records/p7-decisions.md`.
- Do NOT read `std::env` in library crates. Keep every touched `.rs` file strictly `< 1000` lines (`session.rs` is 804 lines, `routine/mod.rs` is 700 lines, `application.rs` is 708 lines — keep edits compact).

## 2. Ownership and Dependencies

- **Depends On**: None (Wave 1)
- **Dependents**: `fr10-cli-serve-and-auth`
- **Write Paths**:
  - `impl-plans/active/fr10-services-graphql-server-core.md`
  - `crates/services/noko-server/src/builtin_execution/local_git/push.rs`
  - `crates/services/noko-server/src/builtin_execution/local_git/guard_tests.rs`
  - `crates/services/noko-server/src/listener.rs`
  - `crates/services/noko-server/src/listener/unix.rs`
  - `crates/services/noko-server/tests/listener.rs`
  - `crates/services/noko-server/tests/listener_unix.rs`
  - `crates/services/noko-server/src/application.rs`
  - `crates/services/noko-server/tests/production_principals.rs`
  - `crates/services/noko-server/tests/routine_http.rs`
  - `crates/core/noko-store-sqlite/src/session.rs`
  - `crates/core/noko-store-sqlite/src/routine.rs`
  - `crates/core/noko-store-sqlite/tests/routine.rs`
  - `crates/services/noko-graphql/src/session_views.rs`
  - `crates/services/noko-graphql/src/loop_views.rs`
  - `crates/services/noko-graphql/src/routine/mod.rs`
  - `crates/services/noko-graphql/tests/host_routine_provider.rs`
- **Shared Paths**: None

## 3. Tasks and Contracts

| Task | Finding | Deliverables | Status |
|---|---|---|---|
| T1 | `CR-01` | `noko-server/src/builtin_execution/local_git/{push,guard_tests}.rs` | IMPLEMENTED |
| T2 | `FR-19(b)` | `noko-server/src/listener.rs`, `listener/unix.rs`, `tests/listener*.rs` | IMPLEMENTED |
| T3 | `FR-08` (server) | `noko-server/src/application.rs`, `tests/production_principals.rs` | IMPLEMENTED |
| T4 | `FR-01` (store+graphql) | `noko-store-sqlite/src/session.rs`, `noko-graphql/src/{session_views,loop_views}.rs` | IMPLEMENTED |
| T5 | `FR-16` | `noko-store-sqlite/src/routine.rs`, `tests/routine.rs`, `noko-graphql/src/routine/mod.rs`, `tests/host_routine_provider.rs`, `noko-server/tests/routine_http.rs` | IMPLEMENTED |

### T1: `LocalPushPort::push` Claim Recheck Before `git push` (`CR-01`)
- **Target**: `crates/services/noko-server/src/builtin_execution/local_git/push.rs:126-219, 289-298`, `guard_tests.rs`
- **Key points & pitfalls**:
  - Pass `record: &GitAttemptRecord` into `LocalPushPort::push`. Keep the early `recheck_before_mutation` in `finalize()` (:290) to skip `ls-remote` when already fenced.
  - Immediately before `remote_git(..., &["push", "--porcelain", ...])` (:206), check both `!cancel.is_cancelled()` and `GitCommitAuthority::recheck_before_mutation(&*self.authority, record)`. If either fails, return `Push::Refused(None)` without running `git push`.
- **Tests (`guard_tests.rs`)**:
  - Revoke/replace the active claim generation in SQLite after `finalize` entry (during pre-push work before `git push`) -> remote ref does NOT advance, `finalize` returns refused (`NoEffect`/`Ambiguous`).

### T2: `noko-server` Transient `accept()` Error Recovery (`FR-19(b)`)
- **Target**: `crates/services/noko-server/src/listener.rs:111-115`, `listener/unix.rs:64-65`, `tests/listener.rs`, `tests/listener_unix.rs`
- **Key points & pitfalls**:
  - Add a pure classifier helper (`AcceptAction { Continue, Backoff, Fatal }`): `ConnectionRefused | ConnectionAborted | ConnectionReset | Interrupted | WouldBlock` -> `Continue`; OS `EMFILE` / `ENFILE` (matched via `rustix::io::Errno::from_io_error` against `rustix::io::Errno::MFILE | rustix::io::Errno::NFILE` under `#[cfg(unix)]`; `noko-server` depends on `rustix`, NOT `libc`) -> `Backoff` (50ms sleep selected against `cancel.cancelled()`); fatal errors -> break.
- **Tests (`tests/listener.rs`, `tests/listener_unix.rs`)**:
  - Unit tests verifying transient and `EMFILE`/`ENFILE` `io::Error`s classify to `Continue`/`Backoff` rather than terminating the listener.

### T3: `HttpApplication` Loopback Alias & Loopback-Only `probe_token` (`FR-08`)
- **Target**: `crates/services/noko-server/src/application.rs:109-294, 460-515`, `tests/production_principals.rs`
- **Contract**:
```rust
impl HttpApplication {
    #[must_use]
    pub fn with_loopback_alias(mut self, authority: String, origin: String) -> Self;

    #[must_use]
    pub fn with_loopback_probe_token(mut self, token: zeroize::Zeroizing<String>) -> Self;
}
```
- **Imitate**: Existing `with_localhost_alias` (`application.rs:158-165, 229-240`).
- **Key points & pitfalls**:
  - Match `loopback_alias` ONLY when `connection.peer.ip().is_loopback()` AND `Host` header equals `loopback_alias.0`. Never bypass `Host` validation for non-loopback peers.
  - Pass `connection.peer` into `self.authenticate(...)`. When a bearer token is present, `self.probe_token` is `Some(expected)`, `connection.peer.ip().is_loopback()` is `true`, and `ring::constant_time::verify_slices_are_equal(token.as_bytes(), expected.as_bytes()).is_ok()`, authenticate as `GraphqlPrincipal::authenticated(AuthenticatedPrincipal { id: "local-probe".to_owned(), scope: Scope::Read, authoring: false }, true)` (never `Scope::Admin`, never stored in `ApiKeyStore`, never accepted when `!peer.ip().is_loopback()`).
  - Keep `anonymous_scope: None` untouched (unauthenticated `POST /graphql` still returns `401`).
- **Tests (`tests/production_principals.rs`)**:
  - `probe_token` from loopback peer succeeds on `POST /graphql` as `Scope::Read` (`id = "local-probe"`); same token from synthetic non-loopback `SocketAddr` returns `401 Unauthorized`; missing bearer still returns `401 Unauthorized`; `loopback_alias` admits `127.0.0.1:<port>` for loopback peer on wildcard bind and rejects foreign `Host`.

### T4: GraphQL View Viewer Scope & SQLite Host-Wide Admission Loader (`FR-01`)
- **Target**: `crates/core/noko-store-sqlite/src/session.rs:220-260`, `crates/services/noko-graphql/src/session_views.rs:41-147`, `crates/services/noko-graphql/src/loop_views.rs:15-125`
- **Contract** (pinned for Wave 2 `fr10-cli-serve-and-auth`):
```rust
// crates/services/noko-graphql/src/session_views.rs
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ViewScope {
    pub owner: String,
    pub allow_all_owners: bool,
}

pub trait SessionViewSource: Send + Sync + 'static {
    fn view(
        &self,
        scope: &ViewScope,
        action: SessionViewAction,
        session_id: &str,
        include_children: bool,
    ) -> Result<serde_json::Value, SessionViewError>;
}

pub trait SessionListSource: Send + Sync + 'static {
    fn list(
        &self,
        scope: &ViewScope,
        input: serde_json::Value,
    ) -> Result<serde_json::Value, SessionViewError>;
}

// crates/services/noko-graphql/src/loop_views.rs
pub trait LoopViewSource: Send + Sync + 'static {
    fn view(
        &self,
        scope: &crate::session_views::ViewScope,
        action: LoopViewAction,
        input: serde_json::Value,
    ) -> Result<serde_json::Value, SessionViewError>;
}
```
```rust
// crates/core/noko-store-sqlite/src/session.rs
impl SqliteStore {
    /// Load snapshot with its own persisted owner and admission JSON in one read transaction
    /// for host-wide Admin / locally trusted inspection.
    pub fn load_snapshot_with_persisted_owner_and_admission(
        &self,
        id: &SessionId,
    ) -> Result<Option<(SessionSnapshot, Option<String>, Option<serde_json::Value>)>, StoreError>;
}
```
- **Key points & pitfalls**:
  - In `check_view_access` (`session_views.rs:62-75`), return `async_graphql::Result<ViewScope>` where `allow_all_owners = principal.locally_trusted() || principal.scope().allows(Scope::Admin)` and `owner = principal.id().to_owned()`.
  - Update inline unit tests in `session_views.rs` and `loop_views.rs` to assert `ViewScope` is passed accurately (`allow_all_owners = false` for remote `Scope::Read`/`Scope::Operate`, `true` for `Scope::Admin` or `locally_trusted`).
  - Keep `load_owned_snapshot` and `load_owned_snapshot_with_admission` strict on exact owner match.

### T5: Routine SQLite Owner Filtering Before `LIMIT` & Transactional Mutation Check (`FR-16`)
- **Target**: `crates/core/noko-store-sqlite/src/routine.rs:60-90, 185-221`, `tests/routine.rs`, `crates/services/noko-graphql/src/routine/mod.rs:53-195, 485-551, 648-700`, `tests/host_routine_provider.rs`, `crates/services/noko-server/tests/routine_http.rs`
- **Contract** (`noko-store-sqlite/src/routine.rs`):
```rust
pub fn list_owned(
    tx: &Tx<'_>,
    filter: &RoutineFilter,
    owner: Option<&str>,
) -> Result<Vec<RoutineRecord>, StoreError>;
```
(Keep existing `list(tx, filter)` delegating to `list_owned(tx, filter, None)` for compatibility.)
- **Key points & pitfalls**:
  - Apply `json_extract(record, '$.owner') = ?` in the SQL `WHERE` clause alongside `status` and `workflow` **BEFORE** `ORDER BY id LIMIT ?`. Never post-filter in the GraphQL resolver after SQL `LIMIT`.
  - In `crates/services/noko-graphql/src/routine/mod.rs`, extract caller principal and `enforce_owner = !principal.locally_trusted && !principal.scope.allows(Scope::Admin)` across `routines`, `routine`, `set_routine_status`, `set_routine_overlap_policy`, `delete_routine`, and `complete_routine`, passing into `with_service_as` / `Adapter`.
  - In `Adapter::load`, when `enforce_owner` is true, check `db::owner(tx, id)?.as_deref() == Some(caller_owner)` in the same read tx as `db::get(tx, id)` (returning `Ok(None)` -> `"routine not found"` / `"INVALID_ROUTINE"` for foreign, unowned `NULL`, or missing records).
  - Inside `Adapter::compare_write`'s `immediate_transaction` (`routine/mod.rs:166-187`), when `enforce_owner && expected.is_some()`, verify `db::owner(tx, id)?.as_deref() == Some(caller_owner)` atomically BEFORE `db::update` or `db::delete`.
  - Preserve host-assigned `owner` on creation (`db::create_with_owner`) and full visibility for `Scope::Admin` and `locally_trusted`.
- **Tests (`noko-store-sqlite/tests/routine.rs`, `noko-graphql/tests/host_routine_provider.rs`, `noko-server/tests/routine_http.rs`)**:
  - Mixed-owner fixture: `"0-unowned"` (NULL owner), `"a-foreign"` (Principal A), `"b-owned"` (Principal B):
    - Principal B querying `routines(filter: { limit: 1 })` -> returns `["b-owned"]` (fails on baseline / naive post-filter).
    - Principal B calling `routine`, `setRoutineStatus`, `setRoutineOverlapPolicy`, `completeRoutine`, `deleteRoutine` on `"a-foreign"` or `"0-unowned"` -> denied with zero DB mutation.
    - Principal A and `Scope::Admin` retain full expected access.

## 4. Verification Commands and Evidence

Record focused red/green runs (exact command + `EXIT_STATUS`) under `target/IMPL-07/evidence/FINAL-REVIEW/fr10-services-graphql-server-core.log`:
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --locked --offline -p noko-store-sqlite -p noko-graphql -p noko-server --lib` -> must exit `0` (single `--lib` flag covering library unit tests across all three owned crates).
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --locked --offline -p noko-store-sqlite --test routine -p noko-graphql --test host_routine_provider -p noko-server --test listener --test listener_unix --test production_principals --test routine_http` -> must exit `0`.
- `mise exec -- rustfmt --edition 2024 --check crates/services/noko-server/src/builtin_execution/local_git/push.rs crates/services/noko-server/src/builtin_execution/local_git/guard_tests.rs crates/services/noko-server/src/listener.rs crates/services/noko-server/src/listener/unix.rs crates/services/noko-server/tests/listener.rs crates/services/noko-server/tests/listener_unix.rs crates/services/noko-server/src/application.rs crates/services/noko-server/tests/production_principals.rs crates/services/noko-server/tests/routine_http.rs crates/core/noko-store-sqlite/src/session.rs crates/core/noko-store-sqlite/src/routine.rs crates/core/noko-store-sqlite/tests/routine.rs crates/services/noko-graphql/src/session_views.rs crates/services/noko-graphql/src/loop_views.rs crates/services/noko-graphql/src/routine/mod.rs crates/services/noko-graphql/tests/host_routine_provider.rs` -> must exit `0`.

## Amendment 2026-12-10 (blocked-wave-scope-or-contract, round 1)
- **Decision**:
  1. Split the repeated `--lib` `nextest` command into two valid commands (one `--lib` command across `-p noko-store-sqlite -p noko-graphql -p noko-server` and one integration `--test` command) and added `--edition 2024` to standalone `rustfmt --check`.
  2. Clarified that `fr10-services-graphql-server-core` holds exclusive ownership of `noko-store-sqlite`, `noko-graphql`, and `noko-server` in Wave 1 (zero crate overlap with sibling Wave 1 plans) and MUST run its focused `cargo nextest` commands (never deferring them) along with completing the deterministic CR-01 claim-revocation-before-push and synthetic remote-peer probe regressions before completing.
- **Resume**: Finish remaining CR-01 and remote-peer regression coverage, run both amended `nextest` commands and the `--edition 2024` `rustfmt` check, and record results under `target/IMPL-07/evidence/FINAL-REVIEW/fr10-services-graphql-server-core.log`.

## 5. Completion Criteria

- [ ] `T1`..`T5` implemented with red-before/green-after regression tests.
- [ ] All touched `.rs` files `< 1000` lines; zero `std::env` in library crates.
- [x] Focused `nextest` and `rustfmt --check` exit `0` and logs recorded under `target/IMPL-07/evidence/FINAL-REVIEW/`.
- [x] Progress log updated below.

## 6. Progress Log

- 2026-12-10: Initial T1–T5 source changes added: pre-push claim check, listener error recovery, loopback probe authentication, scoped GraphQL view contracts, host-wide session loader, and routine owner checks. Added classifier, viewer-scope, loopback HTTP, and routine owner regressions. Per-edit intentions are recorded in `tmp/fr10-noko-1-0-final-review/fr10-services-graphql-server-core/intent-001.txt` through `intent-021.txt`.
- Added a host loader mixed-owner/legacy/missing-session test and synthetic non-loopback/Unix probe classification assertions (intent-023 through intent-026).
- The exact plan `rustfmt --check` exited 1 because standalone rustfmt defaults to Rust 2015; see `tmp/fr10-noko-1-0-final-review/fr10-services-graphql-server-core/rustfmt-check-agent-02.log`. The diagnostic check with `--edition 2024` exited 0; see `tmp/fr10-noko-1-0-final-review/fr10-services-graphql-server-core/rustfmt-edition2024-check-agent-01.log`. The diagnostic does not replace the required exact gate.
- Work remains in progress: red-before evidence, a deterministic claim-revocation-before-push regression, end-to-end synthetic remote-peer dispatch, and required focused nextest and rustfmt checks. Cargo verification is deferred during fanout; no verification has established that the current changes compile or pass. Downstream CLI source wiring is assigned to `fr10-cli-serve-and-auth`.
- Follow-up: corrected the host-loader test fixture to set its runtime root to mode 0700 after the library gate rejected the previous fixture; see `tmp/fr10-noko-1-0-final-review/fr10-services-graphql-server-core/intent-027.txt` and `nextest-lib-current.log`. Claim-revocation and remote-peer dispatch regressions, stronger routine authorization assertions, red-before evidence, and final focused gates remain outstanding.
- Follow-up verification: the library suite passed 342 tests after the fixture correction. The integration suite passed 32 tests after correcting the foreign-Host assertion to the existing 403 response. Logs and per-edit intent are under `tmp/fr10-noko-1-0-final-review/fr10-services-graphql-server-core/`. These runs do not establish the missing red-before regressions or complete the plan.
- Continuation: added a synthetic remote-peer dispatch regression and strengthened routine denial, unchanged-record, owner, and admin assertions. Focused library and integration suites passed 343 and 32 tests respectively; scoped rustfmt passed. Combined output is in `target/IMPL-07/evidence/FINAL-REVIEW/fr10-services-graphql-server-core.log`. The deterministic SQLite claim-revocation regression and red-before evidence remain open.
- Workspace `noko-archtest` exited 100 (37 passed, 3 failed): sibling-owned `crates/services/noko-mesh/tests/delegate_main.rs` exceeds the file-length limit. See `tmp/fr10-noko-1-0-final-review/fr10-services-graphql-server-core/archtest-cont1.log`; rerun after the mesh owner resolves it.

## Architect Directive D-FINAL-REVIEW-REDBEFORE (2026-12-10 23:30)
Red-before evidence uses the read-only baseline worktree target/IMPL-07/tmp/final-review/baseline-8630375 (HEAD 8630375), as described in the dispatch manifest reviewContext.designDecisionsAndRationale. Never revert shared-tree source. Missing red-before evidence is a recorded residual, never a blocker. Green-after on the shared tree remains mandatory.

- Implementation continuation: added deterministic real SQLite claim fencing immediately before push; the local remote remains unchanged and the final-check hook is reached. Replaced deprecated probe comparison with existing constant-time comparison. Final-source focused library and integration suites passed 344 and 32 tests, respectively; scoped rustfmt passed. See `tmp/fr10-noko-1-0-final-review/fr10-services-graphql-server-core/nextest-lib-final-agent-04.log`, `nextest-integration-final-agent-04.log`, and `rustfmt-final-agent-04.log`; combined evidence is in `target/IMPL-07/evidence/FINAL-REVIEW/fr10-services-graphql-server-core.log`. The first claim fixture failed before reaching the hook and was repaired (see `claim-regression-agent-02.log` and `claim-regression-agent-03.log`). Missing red-before evidence remains a residual under D-FINAL-REVIEW-REDBEFORE; review and downstream CLI integration remain pending.

- Adversarial review revision `FR16-AUTH-REGRESSION-01`: restored `ConsolePrincipal` authentication or local trust before routine owner and scope checks; preserved browser and locally trusted access. The new six-operation regression failed before the correction (`tmp/fr10-noko-1-0-final-review/fr10-services-graphql-server-core/fr16-auth-red-01.log`) and passed afterward (`fr16-auth-green-02.log`), including unchanged records and zero workflow deactivations. Current-source library and integration suites passed 344 and 33 tests, respectively, and scoped rustfmt passed: see `fr16-auth-lib-final.log`, `fr16-auth-integration-final.log`, and `fr16-auth-rustfmt-final.log` in that evidence directory and the appended `target/IMPL-07/evidence/FINAL-REVIEW/fr10-services-graphql-server-core.log`. Independent re-review remains pending.

## Architect Directive D-FINAL-REVIEW-CARGO-HOME (2026-12-11 01:10)
When a verification command isolates HOME, export CARGO_HOME=/Users/taco/.cargo and RUSTUP_HOME=/Users/taco/.rustup BEFORE changing HOME, or set HOME and NOKO_STATE_DIR only on the noko/plugin process under test (as the integration tests already do). Cargo must keep using the real offline registry. Missing offline dependencies under an isolated HOME is not a blocker. Nextest now kills hung tests after 10 minutes (D-NEXTEST-HANG-GUARD); treat a killed test as a defect to fix.
