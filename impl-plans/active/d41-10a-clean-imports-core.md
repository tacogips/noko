# Implementation Plan: D41-10A Clean Temporary `noko_sqlitex::turso::` Imports (Core Crates)

- **Plan ID**: `d41-10a-clean-imports-core`
- **Status**: `Ready`
- **Wave**: `5`
- **Depends On**: `["d41-09-promote-facade-and-remove-sqlite"]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-14`
- **Design References**:
  - `design-docs/specs/design-turso-storage.md` (§5.1, §6.2 Wave 5)
- **Related Plans**:
  - **Depends On**: `d41-09-promote-facade-and-remove-sqlite.md`
  - **Parallel Siblings (Wave 5)**: `d41-10b-clean-imports-services-plugins.md`, `d41-10c-clean-imports-root-and-harness.md`
  - **Next (Wave 6)**: `d41-11-final-integration-gate.md`
- **Write Paths**:
  - `crates/core/noko-memory/src`
  - `crates/core/noko-memory/tests`
  - `crates/core/noko-store-sqlite/src`
  - `crates/core/noko-store-sqlite/tests`
  - `crates/core/noko-work/src`
  - `crates/core/noko-work/tests`
  - `crates/core/noko-specialist/src`
  - `crates/core/noko-specialist/tests`
  - `crates/core/noko-retention/src`
  - `crates/core/noko-retention/tests`
  - `target`
  - `impl-plans/active/d41-10a-clean-imports-core.md`
- **Shared Paths**: `[]`
- **Artifact Roots**: `["target"]`

## 1. Intent & Repository Context

`d41-09` promoted `noko_sqlitex::turso::*` to top-level `noko_sqlitex::*` and left a temporary 1-line `pub use crate as turso;` alias so core, service/plugin, and root/harness import cleanups can run in parallel. This plan replaces every `noko_sqlitex::turso::` path with canonical top-level `noko_sqlitex::` across all five migrated core crates (`noko-memory`, `noko-store-sqlite`, `noko-work`, `noko-specialist`, `noko-retention`), automatically covering any submodules created during earlier file splits.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify any `Cargo.toml`, `Cargo.lock`, `crates/foundation/noko-sqlitex/`, or crates outside `Write Paths`.
- Do NOT alter runtime behavior, SQL queries, or test assertions beyond canonicalizing `noko_sqlitex::turso::` -> `noko_sqlitex::`.

## 3. Target Files, Exact Symbols & Signatures

- Across all `.rs` files in `crates/core/{noko-memory,noko-store-sqlite,noko-work,noko-specialist,noko-retention}/{src,tests}`:
  - Replace `noko_sqlitex::turso::` with `noko_sqlitex::` (including `noko_sqlitex::turso::core::` -> `noko_sqlitex::core::` in `noko-memory` `BoundIo` and `pub use noko_sqlitex::turso::Connection;` -> `pub use noko_sqlitex::Connection;` in `noko-store-sqlite/src/lib.rs`).

## 4. Key Pitfalls & What Not To Do

- Do NOT miss newly split submodules created during `d41-02` or `d41-03` (including `crates/core/noko-retention/src/scrub.rs`); verify with `rg -n 'noko_sqlitex::turso' crates/core/noko-memory crates/core/noko-store-sqlite crates/core/noko-work crates/core/noko-specialist crates/core/noko-retention` exiting `1` (do not scan `crates/core/noko-runner`, which is owned by parallel sibling `d41-10c`).

## 5. Test Cases

- Verify zero remaining `noko_sqlitex::turso` imports across the five owned core crates and all five compile, pass clippy, and pass fmt with `--offline --locked`.

## 6. Verification Commands

**Authoritative wrapper policy**: Execute every Cargo command below verbatim with `--offline --locked`, `env RUSTC_WRAPPER=` (`sccache` disabled); do NOT override `CARGO_TARGET_DIR`, `CARGO_HOME`, or Cargo's shared `build_directory` (Cargo and nextest may write anywhere under the authorized `target` directory, including `target/tmp`, in this serial wave).

1. `sh -c 'rg -n "noko_sqlitex::turso" crates/core/noko-memory crates/core/noko-store-sqlite crates/core/noko-work crates/core/noko-specialist crates/core/noko-retention; rc=$?; [ "$rc" -eq 1 ]'` -> exit `0` (zero matches).
2. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo check --offline --locked -p noko-memory -p noko-store-sqlite -p noko-work -p noko-specialist -p noko-retention --all-targets` -> exit `0`.
3. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo clippy --offline --locked -p noko-memory -p noko-store-sqlite -p noko-work -p noko-specialist -p noko-retention --all-targets -- -D warnings` -> exit `0`.
4. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo fmt -p noko-memory -p noko-store-sqlite -p noko-work -p noko-specialist -p noko-retention -- --check` -> exit `0`.

## 7. Completion Criteria

- [ ] `rg -n 'noko_sqlitex::turso' crates/core/noko-memory crates/core/noko-store-sqlite crates/core/noko-work crates/core/noko-specialist crates/core/noko-retention` exits `1`.
- [ ] All five core crates pass `cargo check --offline --locked --all-targets`, `clippy`, and `fmt`; progress log updated.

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

- 2026-12-13: Plan authored and amended (round 1 `target/d41-10a`, round 2 `env RUSTC_WRAPPER=`) during Run 1.
- 2026-12-14: Revised for Run 2 against accepted `design-docs/specs/design-turso-storage.md` (commit `543569e9457caa3c910bba7daec12768e380e5c3`): added `--offline` flags to all `--locked` Cargo verification commands.
- 2026-12-14 (blocked-wave-scope-or-contract, round 1): Removed `CARGO_TARGET_DIR=target/d41-10a`, authorized default Cargo output artifactRoots (`target/debug`, `target/nextest`, `target/CACHEDIR.TAG`), and serialized `dependsOn` (`["d41-09-promote-facade-and-remove-sqlite"]`) to resolve Step 6 build-output conflict.

- 2026-12-14 (architect, outside the workflow amendment budget): Every wave blocked because Cargo and nextest write outside the narrow artifact roots (for example `target/tmp` for integration tests). Replaced the `target/debug`, `target/nextest`, `target/CACHEDIR.TAG` artifact roots and write paths with the whole `target` directory for all D41 plans. Build output under `target/` is regenerable and is never committed. The 30-test compatibility probe suite (`cargo nextest run --offline -p noko-sqlitex --test turso_compat`) passed when the architect ran it.
