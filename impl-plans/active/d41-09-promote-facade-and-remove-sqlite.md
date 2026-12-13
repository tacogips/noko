# Implementation Plan: D41-09 Promote `noko-sqlitex` Facade, Remove SQLite Dependencies, and Externalize `noko-archtest` Bans

- **Plan ID**: `d41-09-promote-facade-and-remove-sqlite`
- **Status**: `Ready`
- **Wave**: `4`
- **Depends On**: `["d41-08-webhooky-plugin-and-harness"]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-14`
- **Design References**:
  - `design-docs/specs/design-turso-storage.md` (§1.4, §2, §5.1, §5.5, §6.2 Wave 5, §7)
  - `design-docs/specs/architecture.md` (§3.1, §3.8 `CoreIsolation`)
  - `design-docs/specs/dependencies.md` (§2.2)
  - `design-docs/specs/decisions.md` (`D41`)
- **Related Plans**:
  - **Depends On**: `d41-02`..`d41-08`
  - **Next (Wave 5 Parallel)**: `d41-10a-clean-imports-core.md`, `d41-10b-clean-imports-services-plugins.md`, `d41-10c-clean-imports-root-and-harness.md`
  - **Final Gate (Wave 6)**: `d41-11-final-integration-gate.md`
- **Write Paths**:
  - `Cargo.toml`
  - `Cargo.lock`
  - `deny.toml`
  - `crates/foundation/noko-sqlitex`
  - `crates/foundation/noko-workspace-hack/Cargo.toml`
  - `crates/tooling/noko-archtest`
  - `testdata/archtest/storage-isolation-bans.toml`
  - `crates/core/noko-memory/Cargo.toml`
  - `crates/core/noko-memory/build.rs`
  - `crates/core/noko-retention/Cargo.toml`
  - `crates/core/noko-specialist/Cargo.toml`
  - `crates/core/noko-store-sqlite/Cargo.toml`
  - `crates/core/noko-work/Cargo.toml`
  - `crates/plugins/web/cli/Cargo.toml`
  - `crates/plugins/web/store/Cargo.toml`
  - `crates/plugins/webhooky/cli/Cargo.toml`
  - `crates/plugins/webhooky/verify/Cargo.toml`
  - `crates/services/noko-adapter/Cargo.toml`
  - `crates/services/noko-bot/Cargo.toml`
  - `crates/services/noko-knowledge/Cargo.toml`
  - `crates/services/noko-mesh/Cargo.toml`
  - `crates/services/noko-orchestrator/Cargo.toml`
  - `crates/services/noko-search/Cargo.toml`
  - `crates/services/noko-tasks/Cargo.toml`
  - `target`
  - `impl-plans/active/d41-09-promote-facade-and-remove-sqlite.md`
- **Shared Paths**: `[]`
- **Artifact Roots**: `["target"]`

## 1. Intent & Repository Context

After Waves 2–3 (`d41-02` through `d41-08`), zero production or test crates use `rusqlite` directly or the legacy top-level `noko_sqlitex::*` SQLite API — all stores run on `noko_sqlitex::turso::*`.

This serial cutover plan: (1) promotes all `noko_sqlitex::turso::*` items (including `snapshot.rs`) to top-level `noko_sqlitex::*`, updates `$crate::turso::ToSql` -> `$crate::ToSql` inside `macro_rules! __noko_turso_params`, deletes all legacy `rusqlite` modules/tests in `crates/foundation/noko-sqlitex`, updates `noko-sqlitex`'s own test imports (including `tests/turso_compat/` and `tests/turso_*.rs`) to top-level `noko_sqlitex::*`, and leaves ONLY a temporary 1-line `pub use crate as turso;` alias in `crates/foundation/noko-sqlitex/src/lib.rs` (deleted immediately after Wave 5's parallel import cleanup in `d41-11`); (2) removes `rusqlite`, `libsqlite3-sys`, `sqlite-plugin`, direct workspace `bindgen = "=0.72.1"`, and `[profile.dev.package.libsqlite3-sys]` from root `Cargo.toml`, all 17 member `Cargo.toml` files, `noko-workspace-hack/Cargo.toml`, and `Cargo.lock`, and deletes `crates/core/noko-memory/build.rs` atomically alongside removing `sqlite-plugin` and `bindgen`; and (3) externalizes `noko-archtest`'s storage-isolation ban list and synthetic fixture crate names into `testdata/archtest/storage-isolation-bans.toml` so `rg -ni 'rusqlite' crates/ src/ tests/` exits `1` with zero matches while preserving 100% of legacy SQLite and Turso isolation bans and tests (`D41-REMOVAL-GATE`).

## 2. Non-Goals & Forbidden Changes

- Do NOT weaken `noko-archtest` `CoreIsolation` bans or remove legacy SQLite ban coverage; load the full ban list from `testdata/archtest/storage-isolation-bans.toml`.
- Do NOT delete or weaken `crates/foundation/noko-sqlitex/tests/turso_compat/` (all 30 compatibility probe tests MUST remain committed and passing).
- Do NOT claim upstream `turso_sdk_kit 0.8.4` / `turso_sync_sdk_kit 0.8.4`'s transitive `bindgen` entry disappears from `Cargo.lock`; only `noko`'s direct workspace `bindgen = "=0.72.1"` entry is removed (upstream transitive `bindgen` is BSD-3-Clause, 0 RustSec advisories).
- Do NOT rewrite `noko_sqlitex::turso::` imports in external consumer crates here (handled cleanly in parallel Wave 5 `d41-10a`, `d41-10b`, and `d41-10c`); DO clean `noko_sqlitex::turso::` inside `crates/foundation/noko-sqlitex/tests/` itself (`tests/turso_compat/` and `tests/turso_*.rs`) so `d41-11`'s `rg -n 'noko_sqlitex::turso' crates/` scan exits `1`.
- Keep every touched Rust file strictly `< 1000` lines with `#![forbid(unsafe_code)]`.

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `crates/tooling/noko-archtest/src/rules.rs:load_tier_forbids` (loading policy TOML from workspace root) and `crates/tooling/noko-archtest/tests/core_isolation.rs`.

### 3.1 `crates/foundation/noko-sqlitex` Promotion & Legacy Removal
- Move all modules from `src/turso/` to top-level `src/` (`conn.rs`, `io.rs`, `snapshot.rs`, `stmt.rs`, `row.rs`, `value.rs`, `cancel.rs`, `options.rs`, `probe.rs`, `migrate.rs`, `error.rs`), deleting all legacy `rusqlite`-backed implementation files and legacy `rusqlite`-only tests (`tests/regressions.rs`, `tests/cancellation_and_modes.rs`, `tests/watcher_threads.rs` once superseded by their Turso ports), and replacing the `rusqlite::Connection::open` fixture-seeding helpers in `tests/turso_regressions.rs` (line 71) and `tests/turso_nofollow_and_recovery.rs` (11 call sites) with `noko_sqlitex::Database::open`.
- Keep `crates/foundation/noko-sqlitex/tests/turso_compat/` intact and update `noko_sqlitex::turso::` -> `noko_sqlitex::` across `crates/foundation/noko-sqlitex/tests/` (including `tests/turso_compat/{support,multiprocess_and_readonly}.rs` and `tests/turso_*.rs`).
- In `crates/foundation/noko-sqlitex/src/lib.rs`: export all promoted Turso facade symbols at top level, update `$crate::turso::ToSql` -> `$crate::ToSql` inside `macro_rules! __noko_turso_params` (so `params!` callers remain valid after `d41-11` deletes the alias), AND include a single temporary compatibility line `pub use crate as turso;` (removed in `d41-11` after Wave 5 cleans external consumer imports).
- Remove `rusqlite` from `crates/foundation/noko-sqlitex/Cargo.toml`.

### 3.2 Workspace & Member Manifest Cleanup (`Cargo.toml`, `Cargo.lock`, `noko-workspace-hack`)
- Root `Cargo.toml`: remove `rusqlite`, `sqlite-plugin`, and `bindgen` from `[workspace.dependencies]`; remove `[profile.dev.package.libsqlite3-sys]`.
- Remove `rusqlite` from all 16 remaining member `Cargo.toml` files (`noko-memory`, `noko-retention`, `noko-specialist`, `noko-store-sqlite`, `noko-work`, `web/{cli,store}`, `webhooky/{cli,verify}`, `noko-adapter`, `noko-bot`, `noko-knowledge`, `noko-mesh`, `noko-orchestrator`, `noko-search`, `noko-tasks`), remove `sqlite-plugin` and `bindgen` from `crates/core/noko-memory/Cargo.toml`, AND delete `crates/core/noko-memory/build.rs` atomically so `bindgen/runtime` feature unification is dropped only once `sqlite-plugin` is gone.
- Update `crates/foundation/noko-workspace-hack/Cargo.toml` and regenerate `Cargo.lock` (`--offline`) so zero `rusqlite`, `libsqlite3-sys`, or `sqlite-plugin` entries remain anywhere in `Cargo.toml` or `Cargo.lock`.

### 3.3 `testdata/archtest/storage-isolation-bans.toml` & `crates/tooling/noko-archtest` (`D41-REMOVAL-GATE`)
- Create `testdata/archtest/storage-isolation-bans.toml`:
```toml
storage = [
  "noko-memory",
  "noko-sqlitex",
  "noko-store-sqlite",
  "turso",
  "turso_core",
  "rusqlite",
  "libsqlite3-sys",
  "sqlite-plugin",
]
```
- `crates/tooling/noko-archtest/src/rules.rs`: replace the hardcoded `let storage = [...]` array with runtime helper `load_storage_isolation_bans(root: &Path)` reading `testdata/archtest/storage-isolation-bans.toml` matching `load_tier_forbids`.
- `crates/tooling/noko-archtest/tests/core_isolation.rs`:
  - Update `loaded_metadata_follows_normal_edges_and_excludes_dev_edges` (lines `111–113`): assert `specialist.contains("turso")` and `specialist.contains("turso_core")` on the live `noko-specialist` normal closure instead of legacy SQLite crate names.
  - Update `live_phase_five_normal_closures_respect_topology` (lines `228–235`) and synthetic isolation tests: load the banned storage crate list from `testdata/archtest/storage-isolation-bans.toml` (zero hardcoded `rusqlite` literals inside `crates/`), and assert that direct/transitive normal edges from `noko-runner`/`noko-observe`/`noko-dirtxn`/`noko-registry` to EVERY listed storage crate (both Turso and legacy SQLite entries) fail `RuleId::CoreIsolation`, while `[dev-dependencies]` edges from `noko-runner` to `noko-store-sqlite`/`noko-memory` pass.

## 4. Key Pitfalls & What Not To Do

- Do NOT leave any comment, test literal, or doc string containing `rusqlite` anywhere inside `crates/`, `src/`, or `tests/` — `rg -ni 'rusqlite' crates/ src/ tests/` MUST exit `1` (zero matches, zero scanner error).
- Do NOT leave `noko_sqlitex::turso::` inside `crates/foundation/noko-sqlitex/tests/` (especially `tests/turso_compat/{support,multiprocess_and_readonly}.rs`) or `$crate::turso::ToSql` inside `macro_rules! __noko_turso_params`.
- Do NOT remove `pub use crate as turso;` yet — Wave 5 (`d41-10a`, `d41-10b`, `d41-10c`) needs it to compile cleanly while updating external consumer imports; `d41-11` removes it.
- Verify `Cargo.lock` contains ZERO `rusqlite`, `libsqlite3-sys`, or `sqlite-plugin` entries after regeneration.

## 5. Test Cases

- `noko-archtest` `core_isolation`: `loaded_metadata_follows_normal_edges_and_excludes_dev_edges` verifies `turso`/`turso_core` on live `noko-specialist`; `live_phase_five_normal_closures_respect_topology` and synthetic tests verify direct and transitive normal edges to every entry in `testdata/archtest/storage-isolation-bans.toml` fail `RuleId::CoreIsolation`; `noko-runner` dev-dependency on `noko-store-sqlite`/`noko-memory` passes.
- `noko-sqlitex`: all 30 `tests/turso_compat/` probes and the entire promoted Turso test suite pass without `rusqlite`.

## 6. Verification Commands

**Authoritative wrapper policy**: Execute every Cargo command below verbatim with `--offline`, `env RUSTC_WRAPPER=` (`sccache` disabled); do NOT override `CARGO_TARGET_DIR`, `CARGO_HOME`, or Cargo's shared `build_directory` (Cargo and nextest may write anywhere under the authorized `target` directory, including `target/tmp`, in this serial wave).

Run in the foreground with symlink-free `REAL_TMP="$(cd -P -- "${TMPDIR:-/tmp}" && pwd -P)"`:

1. `sh -c 'rg -ni "rusqlite" crates/ src/ tests/; rc=$?; [ "$rc" -eq 1 ]'` -> exit `0` (zero matches).
2. `sh -c 'rg -n "rusqlite|libsqlite3-sys|sqlite-plugin" Cargo.toml Cargo.lock; rc=$?; [ "$rc" -eq 1 ]'` -> exit `0` (zero matches).
3. `sh -c 'rg -n "noko_sqlitex::turso" crates/foundation/noko-sqlitex/tests/; rc=$?; [ "$rc" -eq 1 ]'` -> exit `0` (zero matches).
4. `sh -c '! test -e crates/core/noko-memory/build.rs'` -> exit `0` (`build.rs` deleted atomically with `sqlite-plugin`/`bindgen`).
5. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= cargo nextest run --offline -p noko-sqlitex --test turso_compat` -> exit `0` (30 probe tests pass).
6. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= cargo nextest run --offline -p noko-sqlitex -p noko-archtest` -> exit `0`.
7. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo check --offline --workspace` -> exit `0`.
8. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo clippy --offline -p noko-sqlitex -p noko-archtest --all-targets -- -D warnings` -> exit `0`.
9. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo fmt -p noko-sqlitex -p noko-archtest -- --check` -> exit `0`.
10. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo audit --no-fetch` -> exit `0`.
11. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo deny --offline check advisories bans licenses sources` -> exit `0`.

## 7. Completion Criteria

- [ ] `noko-sqlitex` promoted to top-level Turso API (including `snapshot.rs`, updating `$crate::turso::ToSql` -> `$crate::ToSql` inside `__noko_turso_params`, keeping temporary `pub use crate as turso;`), all legacy SQLite code deleted, and `crates/foundation/noko-sqlitex/tests/` (including `tests/turso_compat/`) cleaned of `noko_sqlitex::turso::`.
- [ ] `rusqlite`, `libsqlite3-sys`, `sqlite-plugin`, direct workspace `bindgen`, `[profile.dev.package.libsqlite3-sys]`, and `crates/core/noko-memory/build.rs` removed atomically from all manifests, `Cargo.lock`, and filesystem (`! test -e crates/core/noko-memory/build.rs`).
- [ ] `testdata/archtest/storage-isolation-bans.toml` created and loaded by `noko-archtest`; `core_isolation` tests pass.
- [ ] All three `rg` scans exit `1` (zero matches), 30-test `turso_compat`, `noko-sqlitex`, `noko-archtest`, workspace `cargo check --offline`, `cargo audit --no-fetch`, and `cargo deny --offline check` exit `0`, and progress log is updated.

## Amendment 2026-12-14 (blocked-wave-scope-or-contract, round 1)

- **Blocker**: Wave 1 (`d41-01-foundation-sqlitex-turso`) blocked in Step 6 because §6 required `CARGO_TARGET_DIR=target/d41-01`, whereas Step 6 fanout instructions prohibit overriding `CARGO_TARGET_DIR` and defer shared build-output mutations to serial verification.
- **Decision**:
  1. Remove `CARGO_TARGET_DIR=target/d41-*` from every Cargo verification command across all 13 pending D41 plans. NEVER override `CARGO_TARGET_DIR`, `CARGO_HOME`, or Cargo's configured shared `build_directory` (`/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`).
  2. Replace `target/d41-*` in `writePaths` and `artifactRoots` with Cargo's exact default output paths inside `target/`: `["target"]` (excluding live Riela logs under `target/TURSO`).
  3. Order all 13 pending D41 plans serially via `dependsOn` (`d41-01` -> `d41-02` -> `d41-03` -> `d41-04` -> `d41-05` -> `d41-06` -> `d41-07` -> `d41-08` -> `d41-09` -> `d41-10a` -> `d41-10b` -> `d41-10c` -> `d41-11`) so every plan executes in a single-plan serial wave with exclusive ownership of Cargo's default output paths and zero same-level write clashes.
- **Verification**: Run every §6 Cargo command verbatim with `--offline` (and `--locked` where specified), `env RUSTC_WRAPPER=` (`sccache` disabled), symlink-free `REAL_TMP`, and NO `CARGO_TARGET_DIR` override.


### Linux-only verification (architect amendment 2026-12-14)

The host is macOS (APFS rejects non-UTF-8 file names), so Linux-only regressions such as the non-UTF-8 file name test cannot run natively. Use this path instead; it does not need cargo inside a container:

1. Cross-lint: `mise exec -- env RUSTC_WRAPPER= CC_aarch64_unknown_linux_gnu=target/zig-cross/cc-aarch64-linux AR_aarch64_unknown_linux_gnu=target/zig-cross/ar-aarch64-linux cargo clippy --offline --target aarch64-unknown-linux-gnu -p <crate> --all-targets -- -D warnings`
2. Run on Linux: `target/zig-cross/run-linux-tests.sh -p <crate> --test <test-target> [-- <test filter>]`. It cross-builds the test binary with zig and runs it in an `ubuntu:24.04` container on the local colima VM (no network).
3. If the container runtime is unreachable from the implementation sandbox, do not block. Complete step 1 plus `cargo test --no-run` for the Linux target, record the exact `run-linux-tests.sh` command in the progress log as pending, and finish the plan. The architect runs it after the wave and records the result.

Both wrapper scripts live in the regenerable `target/zig-cross/` directory and are not committed. The architect verified this path on 2026-12-14 with `run-linux-tests.sh -p noko-fsafe --test shared_wal_lock` (1 passed).

## Progress Log

- 2026-12-13: Plan authored and amended (round 1 `target/d41-09`, round 2 `env RUSTC_WRAPPER=`) during Run 1.
- 2026-12-14: Revised for Run 2 against accepted `design-docs/specs/design-turso-storage.md` (commit `543569e9457caa3c910bba7daec12768e380e5c3`): included `snapshot.rs` in promotion, required cleaning `noko_sqlitex::turso::` inside `crates/foundation/noko-sqlitex/tests/` (including `tests/turso_compat/`), added explicit `--test turso_compat` gate, and added `--offline` / `--no-fetch` verification flags.
- 2026-12-14 (Step 5 review fixes `D41-PLAN-MEMORY-BUILD-RS-TIMING` & `D41-PLAN-LOW-NOTES`): Added `crates/core/noko-memory/build.rs` to `writePaths` for atomic deletion alongside `sqlite-plugin`/`bindgen` removal (with `! test -e crates/core/noko-memory/build.rs` verification), and required updating `$crate::turso::ToSql` -> `$crate::ToSql` inside `macro_rules! __noko_turso_params`.
- 2026-12-14 (blocked-wave-scope-or-contract, round 1): Removed `CARGO_TARGET_DIR=target/d41-09`, authorized default Cargo output artifactRoots (`target/debug`, `target/nextest`, `target/CACHEDIR.TAG`), and serialized `dependsOn` (`["d41-08-webhooky-plugin-and-harness"]`) to resolve Step 6 build-output conflict.

- 2026-12-14 (architect, outside the workflow amendment budget): Every wave blocked because Cargo and nextest write outside the narrow artifact roots (for example `target/tmp` for integration tests). Replaced the `target/debug`, `target/nextest`, `target/CACHEDIR.TAG` artifact roots and write paths with the whole `target` directory for all D41 plans. Build output under `target/` is regenerable and is never committed. The 30-test compatibility probe suite (`cargo nextest run --offline -p noko-sqlitex --test turso_compat`) passed when the architect ran it.
