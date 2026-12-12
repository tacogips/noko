# Implementation Plan: D39-13C Integration Test Migration — Plugin, Sandbox, Auth, Voice, and Direct Run Suites

- **Plan ID**: `d39-13c-tests-plugin-sandbox-auth-voice`
- **Status**: `Ready`
- **Wave**: `5`
- **Depends On**:
  - `d39-12-cutover-archtest-and-test-helper`
- **Design References**:
  - `design-docs/specs/design-config-db-workflows.md` (§2.3, §6.2, §8)
  - `design-docs/specs/decisions.md` (`D39`)
- **Write Paths**:
  - `tests/chat_end_to_end.rs`
  - `tests/cli_auth.rs`
  - `tests/cli_list_envelopes.rs`
  - `tests/cli_plugin.rs`
  - `tests/cli_plugin_acquire.rs`
  - `tests/cli_sandbox_container.rs`
  - `tests/cli_success_voice.rs`
  - `tests/cli_voice.rs`
  - `tests/examples_conformance.rs`
  - `tests/run_apple_container.rs`
  - `tests/run_apple_container/positive.rs`
  - `tests/run_direct.rs`
  - `tests/run_git_grant.rs`
  - `tests/run_grants.rs`
  - `tests/run_greeting_container.rs`
  - `target/d39-build/d39-13c-tests-plugin-sandbox-auth-voice`
- **Shared Paths**: `[]`
- **Artifact Roots**:
  - `target/d39-build/d39-13c-tests-plugin-sandbox-auth-voice`

## 1. Intent & Repository Context

Migrate the 15 CLI integration test files (auth, plugin, sandbox, voice, chat, examples conformance, and direct run tests including `tests/run_apple_container/positive.rs`) to `tests/common/config_db.rs` (`IsolatedNokoEnv`), replacing `NOKO_WEB_AUTH_ROOT`, `NOKO_PLUGIN_REGISTRY_URL`, `NOKO_VOICE_HELPER_PATH`, `NOKO_DEFAULT_CONTAINER_*`, legacy `HOME/.noko/config.toml` user config writes, and removed CLI path flags with isolated `XDG_CONFIG_HOME/noko/config.toml` settings and DB-registered workflows.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify `tests/common/*`, `src/`, `crates/`, or any test file outside `Write Paths`.
- Do NOT skip tests with `#[ignore]` or remove security/conformance assertions.
- Keep every touched `.rs` file strictly under `1000` lines.

## 3. Target Files, Exact Symbols & Signatures

Pattern to imitate: `tests/common/config_db.rs:IsolatedNokoEnv`.

- `tests/cli_auth.rs`: configure `[paths].web_auth_root` in `config.toml` instead of `NOKO_WEB_AUTH_ROOT` (and verify `NOKO_WEB_AUTH_ROOT` is ignored).
- `tests/cli_plugin.rs`, `tests/cli_plugin_acquire.rs`, `tests/cli_list_envelopes.rs`: configure `[plugin.catalog].url` and user-scope `[plugin.exec]` in `XDG_CONFIG_HOME/noko/config.toml` instead of `NOKO_PLUGIN_REGISTRY_URL` / `~/.noko/config.toml`.
- `tests/cli_voice.rs`, `tests/cli_success_voice.rs`: configure `[tools].voice_helper_path` instead of `NOKO_VOICE_HELPER_PATH`.
- `tests/cli_sandbox_container.rs`, `tests/run_greeting_container.rs`, `tests/run_apple_container.rs`, and `tests/run_apple_container/positive.rs` (`line 77`): configure `[sandbox.default_container]` and Apple container settings in `IsolatedNokoEnv`'s `0600` `XDG_CONFIG_HOME/noko/config.toml` instead of `NOKO_DEFAULT_CONTAINER_*` or `HOME/.noko/config.toml`.
- `tests/examples_conformance.rs`, `tests/chat_end_to_end.rs`, `tests/run_direct.rs`, `tests/run_git_grant.rs`, `tests/run_grants.rs`: register fixture workflows in SQLite via `IsolatedNokoEnv` instead of passing `--workflow-definition-dir` / `--session-store` / `--artifact-root`.

## 4. Key Pitfalls & What Not To Do

- Ensure `tests/cli_plugin.rs` and `tests/cli_plugin_acquire.rs` keep `0600` permissions on `XDG_CONFIG_HOME/noko/config.toml` and `0700` on parent dirs when writing `[plugin.exec]` / `[plugin.catalog]` settings.
- In `tests/examples_conformance.rs`, import/register each example bundle into the isolated DB via `noko workflow register` / `import` and run by workflow ID.

## 5. Test Cases

- All 14 integration test binaries pass cleanly against the D39 binary.

## 6. Verification Commands

- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-13c-tests-plugin-sandbox-auth-voice" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-13c-tests-plugin-sandbox-auth-voice/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko --test chat_end_to_end --test cli_auth --test cli_list_envelopes --test cli_plugin --test cli_plugin_acquire --test cli_sandbox_container --test cli_success_voice --test cli_voice --test examples_conformance --test run_apple_container --test run_direct --test run_git_grant --test run_grants --test run_greeting_container` — all pass, exit `0`.
- `CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko -- --check` — exit `0`.

## 7. Completion Criteria

- [ ] All 15 files migrated to `IsolatedNokoEnv` and D39 `config.toml` / DB workflow registration.
- [ ] All 14 integration test targets pass under scoped nextest.
- [ ] Every touched `.rs` file `< 1000` lines.

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 2)

- **Decision**: Preventively authorized disjoint `target/d39-build/d39-13c-tests-plugin-sandbox-auth-voice` in both `writePaths` and `artifactRoots`, and updated §6 verification commands to set `NOKO_SCCACHE=0`, `CARGO_TARGET_DIR`, and `CARGO_BUILD_BUILD_DIR` inside that artifact root.
- **Short Scratch Directory Authorization**: `TMPDIR="$HOME/.noko-tmp"` (mode `0700`, symlink-free, 21-byte path) is explicitly authorized for `tempfile::tempdir()` / `IsolatedNokoEnv` during test execution so macOS Unix domain socket paths stay well within `SUN_LEN`.

## Progress Log

- Partial migration: `cli_auth`, `cli_voice`, `cli_success_voice`, `cli_sandbox_container`, and `run_direct` have initial changes; their behavior remains unverified. The remaining ten files still need migration.
- Blocked: the helper uses `TMPDIR`, currently outside the authorized artifact root; the authorized root is too long for macOS Unix sockets. Authorize a short external scratch directory and its verification environment before resuming. Per-edit evidence is under `tmp/d39-config-only-db-workflows/d39-13c-tests-plugin-sandbox-auth-voice/`.

### Session 2026-12-12: migration resumed

- The short scratch directory was authorized in the amendment above, resolving the prior scratch-path blocker.
- Edited the ten previously outstanding test files to use isolated configuration and database-backed workflow registration; reviewed the five earlier partial migrations for the same contract. Behavioral verification remains pending.
- The scoped formatting check passed. The required 14-target nextest run is building; its results are not yet available. Completion criteria remain open until verification finishes.
- Blocked: `examples/event/conformance.toml` still contains removed `--event-root` and `--session-store` options, while `tests/examples_conformance.rs` currently strips them. The canonical example requires a repair outside this plan's authorized write paths, and the test must stop masking the stale options. Resume after the example path is authorized or its owning plan supplies the repair.
- The focused `run_grants` nextest run was interrupted after blocker discovery (exit 130); behavioral verification remains incomplete.
