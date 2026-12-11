# Final Review 1.0: CLI Serve Composition, Auth, GraphQL Views, and Probes Implementation Plan

**Status**: In Progress
**Plan ID**: `fr10-cli-serve-and-auth`
**Wave**: 2
**Design Reference**: `design-docs/specs/design-final-review-1-0.md` (§3.1 `FR-01`, `FR-02`; §3.2 `FR-08`)
**Created**: 2026-12-10
**Last Updated**: 2026-12-10

## 1. Intent, Context, and Non-Goals

Wire Wave 1 service/GraphQL/SQLite security contracts (`fr10-services-graphql-server-core`) into the root `noko` binary's `serve` and `graphql_views` composition:
1. **`FR-01` (CLI composition side)**: Implement `ViewScope`-aware `Sessions` (`SessionListSource` + `SessionViewSource`), `Loops` (`LoopViewSource`), and `LocalViews` (`src/commands/services/graphql/session.rs`) so non-admin remote callers are strictly isolated to their own sessions/loops while `Scope::Admin` / locally trusted callers resolve each session's own persisted owner and admission across mixed-owner stores.
2. **`FR-02` (HTTP TUI control hardening)**: Require `Scope::Admin` on `POST /api/v1/tui/control` (`403 Forbidden` for `Read`/`Operate`), thread `monitor_notifier` into `TuiRoutes`, and pass the shared Clone-backed `PluginInvocationRegistry`, canonical `Composition.executable`, and request/server `CancellationToken` into `tui_plugin::dispatch` for `RunPinned` (keeping `ServeState`, `HandoffService::new`, and `control::request` backwards-compatible).
3. **`FR-08` (`noko serve` probes & IPv6/wildcard bind)**: Separate persisted bind address (`0600` `serve-web.json` read via `noko_fsafe::read_private`), verified local dial address (loopback or wildcard->loopback mapping; concrete non-loopback never receives `probe_token` and fails closed on `graphql`), and bracketed IPv6 HTTP `Host:` authority; mint ephemeral 256-bit `probe_token` on loopback/wildcard binds and execute probes via `noko_httpx::HttpxClient`.

### Non-Goals & Guardrails
- Exclusive owner of root `noko` crate in Wave 2; do NOT touch `src/cli/mod.rs`, `src/commands/maintenance/*`, `src/commands/plugin*`, `src/commands/work/specialist/*`, `src/commands/tui.rs`, `src/commands/run/remote.rs`, `src/commands/services/instance.rs`, `src/commands/sandbox/run.rs`, or `src/composition/apple.rs` (owned by Wave 3 `fr10-cli-commands-specialist-tui`).
- HOME safety: EVERY test invoking `noko` must isolate `HOME` and `NOKO_STATE_DIR` under `target/IMPL-07/tmp/final-review/`.
- Keep `anonymous_scope: None`. Do NOT edit `Cargo.toml`, `Cargo.lock`, `formal/**`, `testdata/parity/**`, or `impl-plans/records/p7-decisions.md`.
- Keep every touched `.rs` file strictly `< 1000` lines.

## 2. Ownership and Dependencies

- **Depends On**: `fr10-services-graphql-server-core`, `fr10-foundation-fsafe-httpx`
- **Dependents**: `fr10-cli-commands-specialist-tui`
- **Write Paths**:
  - `impl-plans/active/fr10-cli-serve-and-auth.md`
  - `src/composition/graphql_views/sessions.rs`
  - `src/composition/graphql_views/loops.rs`
  - `src/composition/graphql_views/tests.rs`
  - `src/commands/services/graphql/session.rs`
  - `src/composition/serve/tui_http.rs`
  - `src/composition/serve/tui_plugin.rs`
  - `src/composition/serve/tui_plugin/catalog_tests.rs`
  - `src/composition/serve/control.rs`
  - `src/composition/serve/control_tests.rs`
  - `src/composition/serve/application.rs`
  - `src/composition/serve/http.rs`
  - `src/composition/serve/lifecycle.rs`
  - `tests/cli_serve_graphql_views.rs`
  - `tests/cli_serve.rs`
- **Shared Paths**: None

## 3. Tasks and Contracts

| Task | Finding | Deliverables | Status |
|---|---|---|---|
| T1 | `FR-01` | `src/composition/graphql_views/{sessions,loops,tests}.rs`, `src/commands/services/graphql/session.rs`, `tests/cli_serve_graphql_views.rs` | IMPLEMENTED |
| T2 | `FR-02` | `src/composition/serve/{tui_http,tui_plugin,control,application,control_tests}.rs`, `tui_plugin/catalog_tests.rs` | IMPLEMENTED |
| T3 | `FR-08` | `src/composition/serve/{http,lifecycle,application}.rs`, `tests/cli_serve.rs` | IMPLEMENTED |

### T1: Owner-Scoped Session & Loop GraphQL Views + Host-Wide Mixed-Owner Policy Lookup (`FR-01`)
- **Target**: `src/composition/graphql_views/sessions.rs:13-95`, `loops.rs:16-195`, `tests.rs`, `src/commands/services/graphql/session.rs`, `tests/cli_serve_graphql_views.rs`
- **Key points & pitfalls**:
  - Implement updated `SessionListSource::list(&self, scope: &ViewScope, ...)`, `SessionViewSource::view(&self, scope: &ViewScope, ...)`, and `LoopViewSource::view(&self, scope: &ViewScope, ...)` (matching Wave 1 `fr10-services-graphql-server-core` signatures).
  - For `!scope.allow_all_owners`:
    - `Sessions::list` and `Loops::list` join `workflow_execution_owners` (`WHERE owner = ?1`) before projection.
    - Single-session reads (`workflowSession`, `sessionProgress`, `sessionHealth`, `loopEvidence`, `loopEvidenceDiff` baseline and target) use `store.load_owned_snapshot(&id, &scope.owner)` (returning `SESSION_NOT_FOUND` on foreign or unowned sessions); child rollups include only children owned by `&scope.owner`.
    - `Loops::policy` uses `store.load_owned_snapshot_with_admission(&snapshot.session_id, &scope.owner)` (never hardcoded `local_session_owner_id()`).
  - For `scope.allow_all_owners == true` (`Scope::Admin` or `locally_trusted`):
    - Use `store.load_snapshot_with_persisted_owner_and_admission(&snapshot.session_id)` per session so each session's own persisted owner and pinned admission are evaluated independently. Skip legacy unowned sessions lacking pinned admission in `loopSessions`/`loopWorkflowStats` (`"gate policy pending: session has no pinned workflow source"`) rather than failing the whole host-wide request; preserve pinned workflow ID verification when admission exists.
  - Update `LocalViews` (`src/commands/services/graphql/session.rs`) to accept `&ViewScope` cleanly, and update `tests/cli_serve_graphql_views.rs` to issue `Scope::Admin` for host-local CLI session inspection.
- **Tests (`tests/cli_serve_graphql_views.rs`)**:
  - Mixed-owner fixture with local-owned pinned loop + remote Principal A pinned loop:
    - `Scope::Admin` lists and counts BOTH loops in `loopSessions` and `loopWorkflowStats` without error.
    - Principal A (`Scope::Operate`) sees/counts ONLY Principal A's loop.
    - Principal B (`Scope::Read` / `Scope::Operate`) gets empty `workflowSessions`/`loopSessions`, zero counts in `loopWorkflowStats`, and `SESSION_NOT_FOUND` on direct lookups of both Principal A's and local-owner's sessions.

### T2: Harden HTTP TUI Control Endpoint & `RunPinned` (`FR-02`)
- **Target**: `src/composition/serve/tui_http.rs:82-125`, `tui_plugin.rs:35-165`, `control.rs`, `application.rs`, `lifecycle.rs`, `control_tests.rs`, `tui_plugin/catalog_tests.rs`
- **Key points & pitfalls**:
  - `PluginInvocationRegistry` is already a `Clone` handle (matching `lifecycle.rs:55,222` and `application.rs:23`); pass `PluginInvocationRegistry` directly — do **NOT** wrap it in an extra `Arc`.
  - **Strict backwards-compatibility boundary**: do **NOT** change `ServeState` struct fields, `HandoffService::new`, or `control::request`'s existing signature (constructed by non-owned files `src/composition/serve.rs`, `control_transport_tests.rs`, `graphql_bundle.rs`, and `acp_registry.rs`).
  - Wire cleanly strictly within owned files:
    1. In `TuiRoutes::handle` (`tui_http.rs:82`), enforce `principal.scope.allows(noko_graphql::Scope::Admin)` -> return `403 Forbidden` for `Scope::Read` and `Scope::Operate`.
    2. From `application::build`, pass `monitor_notifier` (`Some(notifier.clone())`), `registry.clone()`, `ctx.executable.clone()`, and `cancel.clone()` into `TuiRoutes::new` (instead of passing `None` into `manual_control_blocking`).
    3. From `lifecycle.rs`, pass `ctx.executable.clone()` into `control::serve` (which already holds `state.execution.registry` and `state.cancel`).
    4. Add a new `HandoffService::dispatch_with_plugin_runtime(&self, ..., registry: PluginInvocationRegistry, executable: PathBuf, cancel: CancellationToken)` method forwarding `(registry, executable, cancel)` into `tui_plugin::dispatch` for both HTTP (`tui_http.rs`) and Unix control (`control.rs`) paths, while keeping `HandoffService::dispatch` delegating with fallback defaults for existing unit tests.
  - Inside `tui_plugin::dispatch` for `PluginRequest::RunPinned`, use the passed `PluginInvocationRegistry`, canonical `executable` (never `std::env::current_exe()`), and `CancellationToken`.
- **Tests (`control_tests.rs`, `tui_plugin/catalog_tests.rs`, `tests/cli_serve.rs`)**:
  - `Scope::Operate` bearer to `POST /api/v1/tui/control` (`tui.plugin`, `tui.set_sandbox_ceiling`, `tui.settings_change`, `tui.drones`) -> `403 Forbidden`; `Scope::Admin` -> succeeds.
  - `tui.plugin` `RunPinned` registers token on the shared `PluginInvocationRegistry` and cancels promptly when server/request token cancels.

### T3: `noko serve` Probe Bind/Dial/Authority Separation & Ephemeral `probe_token` (`FR-08`)
- **Target**: `src/composition/serve/http.rs:1-64`, `lifecycle.rs:300-316`, `application.rs:126-195`, `tests/cli_serve.rs`
- **Key points & pitfalls**:
  - Read `~/.noko/serve-web.json` via `noko_fsafe::read_private` with `OwnerCheck { want_dir: false, require_single_link: true, allowed_perm: Some(0o600) }`; parse `host` as literal `IpAddr` (reject non-IP hostnames) and `port` as nonzero `u16`.
  - Compute local dial address & HTTP authority:
    - `bind_ip.is_loopback()` -> dial `(bind_ip, port)` (`is_verified_loopback = true`), bracket IPv6 as `[{ip}]:{port}`.
    - `bind_ip.is_unspecified()` (`0.0.0.0` -> `127.0.0.1`, `::` -> `::1`) -> dial mapped loopback IP (`is_verified_loopback = true`), attach `HttpApplication::with_loopback_alias(...)` on the server listener.
    - Concrete non-loopback, non-unspecified IP -> `status`/`health`/`overview` dial `(bind_ip, port)` with **NO** bearer token; `graphql` probe MUST NOT transmit `probe_token` and MUST fail closed with an explicit error stating local GraphQL probing requires a loopback or wildcard listener.
  - When `bound.ip().is_loopback() || bound.ip().is_unspecified()`, mint an ephemeral 256-bit random `probe_token` persisted only in `0600` `serve-web.json` (removed on exit) and wire `HttpApplication::with_loopback_probe_token(...)` (keeping `anonymous_scope: None`).
  - Execute probe HTTP requests using `noko_httpx::HttpxClient` (bounded timeout, bounded body size, `RedirectPolicy::RefuseRedirects`, chunked-encoding support).
- **Tests (`tests/cli_serve.rs`, isolated `HOME`/`NOKO_STATE_DIR`)**:
  - `serve --host 127.0.0.1 --port 0`, `--host ::1 --port 0`, and `--host 0.0.0.0 --port 0` all succeed on `status`, `health`, `overview`, and `graphql`.
  - Unauthenticated `POST /graphql` still returns `401 Unauthorized`, and `local-probe` cannot list/read user sessions.
  - Concrete non-loopback IP in `serve-web.json` never transmits `probe_token` and fails closed on `graphql` probe.

## 4. Verification Commands and Evidence

Record focused red/green runs (exact command + `EXIT_STATUS`, isolated `HOME`/`NOKO_STATE_DIR` under `target/IMPL-07/tmp/final-review/serve/`) under `target/IMPL-07/evidence/FINAL-REVIEW/fr10-cli-serve-and-auth.log`:
- `HOME="$PWD/target/IMPL-07/tmp/final-review/serve/home" NOKO_STATE_DIR="$PWD/target/IMPL-07/tmp/final-review/serve/state" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --locked --offline -p noko --test cli_serve_graphql_views --test cli_serve` -> must exit `0` (runs integration tests unfiltered).
- `HOME="$PWD/target/IMPL-07/tmp/final-review/serve/home" NOKO_STATE_DIR="$PWD/target/IMPL-07/tmp/final-review/serve/state" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --locked --offline -p noko --lib -E 'test(graphql_views) | test(composition::serve::)'` -> must exit `0` (runs `src/composition/{graphql_views,serve}` library unit tests).
- `mise exec -- rustfmt --edition 2024 --check src/composition/graphql_views/sessions.rs src/composition/graphql_views/loops.rs src/composition/graphql_views/tests.rs src/commands/services/graphql/session.rs src/composition/serve/tui_http.rs src/composition/serve/tui_plugin.rs src/composition/serve/tui_plugin/catalog_tests.rs src/composition/serve/control.rs src/composition/serve/control_tests.rs src/composition/serve/application.rs src/composition/serve/http.rs src/composition/serve/lifecycle.rs tests/cli_serve_graphql_views.rs tests/cli_serve.rs` -> must exit `0`.

## Amendment 2026-12-10 (blocked-wave-scope-or-contract, round 1)
- **Decision**: Added `--edition 2024` to standalone `rustfmt --check` matching workspace `Cargo.toml` (`edition = "2024"`), and confirmed that standard Cargo compiler outputs in gitignored `target/` (with `CARGO_TARGET_DIR` and `CARGO_BUILD_BUILD_DIR` unset and `artifactRoots: []`) are authorized runtime outputs outside tracked plan paths.

## 5. Completion Criteria

- [x] `T1`..`T3` implemented with green-after regression tests (red-before optional under D-FINAL-REVIEW-REDBEFORE-2).
- [x] All touched `.rs` files `< 1000` lines; test subprocesses use isolated `HOME`.
- [x] Focused nextest and package formatting checks passed; logs are under `target/IMPL-07/evidence/FR10-SERVE/`.
- [x] Progress log updated below.
- [x] Strict Clippy passes for `noko` with `--no-deps`; the concurrent SQLite dependency lint remains pending in its own slice.

## 6. Progress Log

- 2026-12-11 review repair: Added HTTP mixed-owner authorization and probe-token isolation regressions. `http_views_enforce_mixed_owner_scopes` pins disclosure of foreign sessions and incorrect mixed-owner loop admission. `serve_probes_work_for_loopback_ipv6_and_wildcard` pins probe credentials exposing persisted user sessions. After final edits, integration 24/24 and library 68/68 passed (`target/IMPL-07/evidence/FR10-SERVE/{integration,unit}.log`); `noko` strict Clippy with `--no-deps` passed (`clippy.log`), as did package formatting (`fmt.log`, `fmt-check.log`). The separate `noko-store-sqlite` lint remains pending in its own slice.

- 2026-12-11: Implemented owner-scoped views, admin-only TUI control and shared plugin runtime cancellation, and private loopback probe credentials and address handling. Focused integration tests passed (23), serve unit tests passed (63), and GraphQL view tests passed (5); see `target/IMPL-07/evidence/FR10-SERVE/{integration,unit,views-all}.log`. Package formatting passed (`fmt-check.log`). Strict Clippy is blocked by `clippy::type_complexity` in the concurrently modified `crates/core/noko-store-sqlite/src/session.rs:251` (`clippy.log`).
- `owner_scopes_hide_foreign_and_unowned_sessions_and_children` pins cross-owner and unowned session and child disclosure.
- `mixed_owner_pinned_loops_resolve_each_admission` pins mixed-owner admission failures and owner-filtered loop counts.
- `host_control_requires_admin_for_all_operations` pins non-admin access to privileged TUI controls.
- `run_pinned_uses_shared_registry_and_cancels` pins disconnected invocation registration and lost cancellation.
- `serve_probes_work_for_loopback_ipv6_and_wildcard` pins failed IPv6 and wildcard probes and unauthenticated GraphQL access.
- `graphql_probe_rejects_non_loopback_and_private_state_is_required` pins remote probe-token disclosure and unsafe state-file permissions.

## Architect Directive D-FINAL-REVIEW-REDBEFORE (2026-12-10 23:30)
Red-before evidence uses the read-only baseline worktree target/IMPL-07/tmp/final-review/baseline-8630375 (HEAD 8630375), as described in the dispatch manifest reviewContext.designDecisionsAndRationale. Never revert shared-tree source. Missing red-before evidence is a recorded residual, never a blocker. Green-after on the shared tree remains mandatory.

## Architect Directive D-FINAL-REVIEW-CARGO-HOME (2026-12-11 01:10)
When a verification command isolates HOME, export CARGO_HOME=/Users/taco/.cargo and RUSTUP_HOME=/Users/taco/.rustup BEFORE changing HOME, or set HOME and NOKO_STATE_DIR only on the noko/plugin process under test (as the integration tests already do). Cargo must keep using the real offline registry. Missing offline dependencies under an isolated HOME is not a blocker. Nextest now kills hung tests after 10 minutes (D-NEXTEST-HANG-GUARD); treat a killed test as a defect to fix.
