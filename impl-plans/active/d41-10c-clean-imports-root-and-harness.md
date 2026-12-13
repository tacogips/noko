# Implementation Plan: D41-10C Clean Temporary `noko_sqlitex::turso::` Imports (Root `src/`, `tests/`, Formal Harness, `noko-runner` Tests)

- **Plan ID**: `d41-10c-clean-imports-root-and-harness`
- **Status**: `Ready`
- **Wave**: `5`
- **Depends On**: `["d41-10b-clean-imports-services-plugins"]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-14`
- **Design References**:
  - `design-docs/specs/design-turso-storage.md` (§5.1, §6.2 Wave 5)
- **Related Plans**:
  - **Depends On**: `d41-09-promote-facade-and-remove-sqlite.md`
  - **Parallel Siblings (Wave 5)**: `d41-10a-clean-imports-core.md`, `d41-10b-clean-imports-services-plugins.md`
  - **Next (Wave 6)**: `d41-11-final-integration-gate.md`
- **Write Paths**: See manifest `plans[d41-10c-clean-imports-root-and-harness].writePaths` (exact validated set covering 100% of Wave 2–3 files in root `src/` and `tests/`, `crates/tooling/noko-formal-harness` including `src/adapters/core/session_store.rs`, `src/storediff/specialist`, and `tests/storediff_session.rs`, `crates/core/noko-runner/{src/runner/execution/tests/riela_resume.rs,tests/{fanout_external,rerun_review_findings,route_publication}.rs}`, split-safe companion submodules `src/composition/execution/resolve/helpers.rs`, `src/composition/execution/tests/build/helpers.rs`, `src/composition/mesh/helpers.rs`, artifact roots `target/debug`, `target/nextest`, `target/CACHEDIR.TAG`, plus `impl-plans/active/d41-10c-clean-imports-root-and-harness.md`).
- **Shared Paths**: `[]`
- **Artifact Roots**: `["target"]`

## 1. Intent & Repository Context

Parallel sibling to `d41-10a` (core crates) and `d41-10b` (services, plugins, binaries): replaces every temporary `noko_sqlitex::turso::` import path with canonical top-level `noko_sqlitex::` across 100% of Wave 2–3 touched files in root `src/`, root `tests/`, `crates/tooling/noko-formal-harness`, and `crates/core/noko-runner` tests, keeping every Wave 5 plan comfortably under the 512-entry snapshot cap so `d41-11` can remove `pub use crate as turso;` cleanly.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify any `Cargo.toml`, `Cargo.lock`, `crates/foundation/noko-sqlitex/`, `crates/core/{noko-memory,noko-store-sqlite,noko-work,noko-specialist,noko-retention}/` (owned by `d41-10a`), or `crates/services/`, `crates/plugins/`, `bins/` (owned by `d41-10b`).
- Do NOT alter runtime behavior, SQL queries, or test assertions beyond canonicalizing `noko_sqlitex::turso::` -> `noko_sqlitex::`.

## 3. Target Files, Exact Symbols & Signatures

- Across all `.rs` files in `Write Paths` (`src/`, `tests/`, `crates/tooling/noko-formal-harness/`, `crates/core/noko-runner/`):
  - Replace every `noko_sqlitex::turso::` occurrence with `noko_sqlitex::` (including `src/composition/instances/tui_snapshot.rs`, `tests/serve_autonomy_e2e.rs`, `crates/tooling/noko-formal-harness/src/adapters/plugins_swa/webhooky_security.rs`, and any split submodules created in `d41-03` or `d41-07`).

## 4. Key Pitfalls & What Not To Do

- Do NOT miss newly split submodules (`src/composition/execution/resolve/helpers.rs`, `src/composition/execution/tests/build/helpers.rs`, `src/composition/mesh/helpers.rs`, `crates/tooling/noko-formal-harness/src/storediff/specialist/*`); verify with `rg -n 'noko_sqlitex::turso' src/ tests/ crates/tooling/ crates/core/noko-runner/` exiting `1`.

## 5. Test Cases

- Verify zero remaining `noko_sqlitex::turso` imports across `src/`, `tests/`, `crates/tooling/`, and `crates/core/noko-runner/`, and verify `noko`, `noko-formal-harness`, and `noko-runner` pass `cargo check --offline --locked --all-targets`, `clippy`, and `fmt`.

## 6. Verification Commands

**Authoritative wrapper policy**: Execute every Cargo command below verbatim with `--offline --locked`, `env RUSTC_WRAPPER=` (`sccache` disabled); do NOT override `CARGO_TARGET_DIR`, `CARGO_HOME`, or Cargo's shared `build_directory` (Cargo and nextest may write anywhere under the authorized `target` directory, including `target/tmp`, in this serial wave).

1. `sh -c 'rg -n "noko_sqlitex::turso" src/ tests/ crates/tooling/ crates/core/noko-runner/; rc=$?; [ "$rc" -eq 1 ]'` -> exit `0` (zero matches).
2. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo check --offline --locked -p noko -p noko-formal-harness -p noko-runner --all-targets` -> exit `0`.
3. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo clippy --offline --locked -p noko -p noko-formal-harness -p noko-runner --all-targets -- -D warnings` -> exit `0`.
4. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo fmt -p noko -p noko-formal-harness -p noko-runner -- --check` -> exit `0`.

## 7. Completion Criteria

- [ ] `rg -n 'noko_sqlitex::turso' src/ tests/ crates/tooling/ crates/core/noko-runner/` exits `1`.
- [ ] `noko`, `noko-formal-harness`, and `noko-runner` pass `cargo check --offline --locked --all-targets`, `clippy`, and `fmt`; progress log updated.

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

- 2026-12-13: Plan authored and amended (round 1 `target/d41-10c`, round 2 `env RUSTC_WRAPPER=`) during Run 1.
- 2026-12-14: Revised for Run 2 against accepted `design-docs/specs/design-turso-storage.md` (commit `543569e9457caa3c910bba7daec12768e380e5c3`): mirrored `d41-03` formal-harness paths (`session_store.rs`, `storediff_session.rs`) and added `--offline` flags to all `--locked` Cargo verification commands.
- 2026-12-14 (blocked-wave-scope-or-contract, round 1): Removed `CARGO_TARGET_DIR=target/d41-10c`, authorized default Cargo output artifactRoots (`target/debug`, `target/nextest`, `target/CACHEDIR.TAG`), and serialized `dependsOn` (`["d41-10b-clean-imports-services-plugins"]`) to resolve Step 6 build-output conflict.

- 2026-12-14 (architect, outside the workflow amendment budget): Every wave blocked because Cargo and nextest write outside the narrow artifact roots (for example `target/tmp` for integration tests). Replaced the `target/debug`, `target/nextest`, `target/CACHEDIR.TAG` artifact roots and write paths with the whole `target` directory for all D41 plans. Build output under `target/` is regenerable and is never committed. The 30-test compatibility probe suite (`cargo nextest run --offline -p noko-sqlitex --test turso_compat`) passed when the architect ran it.
