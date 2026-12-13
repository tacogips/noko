# Implementation Plan: D41-10B Clean Temporary `noko_sqlitex::turso::` Imports (Services, Plugins, Binaries)

- **Plan ID**: `d41-10b-clean-imports-services-plugins`
- **Status**: `Ready`
- **Wave**: `5`
- **Depends On**: `["d41-10a-clean-imports-core"]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-14`
- **Design References**:
  - `design-docs/specs/design-turso-storage.md` (§5.1, §6.2 Wave 5)
- **Related Plans**:
  - **Depends On**: `d41-09-promote-facade-and-remove-sqlite.md`
  - **Parallel Siblings (Wave 5)**: `d41-10a-clean-imports-core.md`, `d41-10c-clean-imports-root-and-harness.md`
  - **Next (Wave 6)**: `d41-11-final-integration-gate.md`
- **Write Paths**: See manifest `plans[d41-10b-clean-imports-services-plugins].writePaths` (exact validated set covering `crates/services/noko-{tasks,knowledge,search,bot,orchestrator,mesh}/{src,tests}`, ALL `d41-03`-owned files in `crates/services/{noko-adapter,noko-graphql,noko-server}` including `crates/services/noko-graphql/tests/handover_disk/helpers.rs`, `crates/plugins/{web,webhooky,x/read,apple}` source/test dirs, and `bins/noko-{web,webhooky,x-reader,apple,apple-reader,instagram-reader}`, artifact roots `target/debug`, `target/nextest`, `target/CACHEDIR.TAG`, plus `impl-plans/active/d41-10b-clean-imports-services-plugins.md`).
- **Shared Paths**: `[]`
- **Artifact Roots**: `["target"]`

## 1. Intent & Repository Context

Parallel sibling to `d41-10a` (core crates) and `d41-10c` (root `src/`, `tests/`, `noko-formal-harness`, `noko-runner`): replaces every temporary `noko_sqlitex::turso::` import path with canonical top-level `noko_sqlitex::` across 100% of Wave 2–3 service crates (including all `d41-03`-touched files in `noko-adapter`, `noko-graphql`, and `noko-server`), plugin crates, and thin binaries so `d41-11` can remove the temporary `pub use crate as turso;` alias cleanly.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify any `Cargo.toml`, `Cargo.lock`, `crates/foundation/noko-sqlitex/`, `crates/core/` (owned by `d41-10a`/`d41-10c`), or `src/`, `tests/`, `crates/tooling/` (owned by `d41-10c`).
- Do NOT alter runtime behavior, SQL queries, or test assertions beyond canonicalizing `noko_sqlitex::turso::` -> `noko_sqlitex::`.

## 3. Target Files, Exact Symbols & Signatures

- Across all `.rs` files in `Write Paths` (`crates/services/*`, `crates/plugins/*`, `bins/*`):
  - Replace every `noko_sqlitex::turso::` occurrence with `noko_sqlitex::`.

## 4. Key Pitfalls & What Not To Do

- Do NOT miss newly split submodules created during `d41-03`, `d41-06`, or `d41-07` (including `crates/services/noko-graphql/tests/handover_disk/helpers.rs`); verify with `rg -n 'noko_sqlitex::turso' crates/services/ crates/plugins/ bins/` exiting `1`.

## 5. Test Cases

- Verify zero remaining `noko_sqlitex::turso` imports across `crates/services/`, `crates/plugins/`, and `bins/`, and every modified crate compiles, passes clippy, and passes fmt with `--offline --locked`.

## 6. Verification Commands

**Authoritative wrapper policy**: Execute every Cargo command below verbatim with `--offline --locked`, `env RUSTC_WRAPPER=` (`sccache` disabled); do NOT override `CARGO_TARGET_DIR`, `CARGO_HOME`, or Cargo's shared `build_directory` (Cargo and nextest may write anywhere under the authorized `target` directory, including `target/tmp`, in this serial wave).

1. `sh -c 'rg -n "noko_sqlitex::turso" crates/services/ crates/plugins/ bins/; rc=$?; [ "$rc" -eq 1 ]'` -> exit `0` (zero matches).
2. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo check --offline --locked -p noko-tasks -p noko-knowledge -p noko-search -p noko-bot -p noko-orchestrator -p noko-mesh -p noko-adapter -p noko-graphql -p noko-server -p noko-plugin-web-store -p noko-plugin-web-cli -p noko-plugin-webhooky-verify -p noko-plugin-webhooky-cli -p noko-plugin-x-read -p noko-plugin-apple-mail -p noko-plugin-apple-notifications -p noko-web -p noko-webhooky -p noko-x-reader -p noko-apple -p noko-apple-reader -p noko-instagram-reader --all-targets` -> exit `0`.
3. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo clippy --offline --locked -p noko-tasks -p noko-knowledge -p noko-search -p noko-bot -p noko-orchestrator -p noko-mesh -p noko-adapter -p noko-graphql -p noko-server -p noko-plugin-web-store -p noko-plugin-web-cli -p noko-plugin-webhooky-verify -p noko-plugin-webhooky-cli -p noko-plugin-x-read -p noko-plugin-apple-mail -p noko-plugin-apple-notifications -p noko-web -p noko-webhooky -p noko-x-reader -p noko-apple -p noko-apple-reader -p noko-instagram-reader --all-targets -- -D warnings` -> exit `0`.
4. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo fmt -p noko-tasks -p noko-knowledge -p noko-search -p noko-bot -p noko-orchestrator -p noko-mesh -p noko-adapter -p noko-graphql -p noko-server -p noko-plugin-web-store -p noko-plugin-web-cli -p noko-plugin-webhooky-verify -p noko-plugin-webhooky-cli -p noko-plugin-x-read -p noko-plugin-apple-mail -p noko-plugin-apple-notifications -p noko-web -p noko-webhooky -p noko-x-reader -p noko-apple -p noko-apple-reader -p noko-instagram-reader -- --check` -> exit `0`.

## 7. Completion Criteria

- [ ] `rg -n 'noko_sqlitex::turso' crates/services/ crates/plugins/ bins/` exits `1`.
- [ ] Every modified service, plugin, and binary crate passes `cargo check --offline --locked --all-targets`, `clippy`, and `fmt`; progress log updated.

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

- 2026-12-13: Plan authored and amended (round 1 `target/d41-10b`, round 2 `env RUSTC_WRAPPER=`) during Run 1.
- 2026-12-14: Revised for Run 2 against accepted `design-docs/specs/design-turso-storage.md` (commit `543569e9457caa3c910bba7daec12768e380e5c3`): added `--offline` flags to all `--locked` Cargo verification commands.
- 2026-12-14 (blocked-wave-scope-or-contract, round 1): Removed `CARGO_TARGET_DIR=target/d41-10b`, authorized default Cargo output artifactRoots (`target/debug`, `target/nextest`, `target/CACHEDIR.TAG`), and serialized `dependsOn` (`["d41-10a-clean-imports-core"]`) to resolve Step 6 build-output conflict.

- 2026-12-14 (architect, outside the workflow amendment budget): Every wave blocked because Cargo and nextest write outside the narrow artifact roots (for example `target/tmp` for integration tests). Replaced the `target/debug`, `target/nextest`, `target/CACHEDIR.TAG` artifact roots and write paths with the whole `target` directory for all D41 plans. Build output under `target/` is regenerable and is never committed. The 30-test compatibility probe suite (`cargo nextest run --offline -p noko-sqlitex --test turso_compat`) passed when the architect ran it.
