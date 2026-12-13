# Implementation Plan: D41-10B Clean Temporary `noko_sqlitex::turso::` Imports (Services, Plugins, Binaries)

- **Plan ID**: `d41-10b-clean-imports-services-plugins`
- **Status**: `Ready`
- **Wave**: `5`
- **Depends On**: `["d41-09-promote-facade-and-remove-sqlite"]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-13`
- **Design References**:
  - `design-docs/specs/design-turso-storage.md` (§5.1, §6.2 Wave 5)
- **Related Plans**:
  - **Depends On**: `d41-09-promote-facade-and-remove-sqlite.md`
  - **Parallel Siblings (Wave 5)**: `d41-10a-clean-imports-core.md`, `d41-10c-clean-imports-root-and-harness.md`
  - **Next (Wave 6)**: `d41-11-final-integration-gate.md`
- **Write Paths**: See manifest `plans[d41-10b-clean-imports-services-plugins].writePaths` (exact validated set covering `crates/services/noko-{tasks,knowledge,search,bot,orchestrator,mesh}/{src,tests}`, ALL `d41-03`-owned files in `crates/services/{noko-adapter,noko-graphql,noko-server}` including `crates/services/noko-graphql/tests/handover_disk/helpers.rs`, `crates/plugins/{web,webhooky,x/read,apple}` source/test dirs, and `bins/noko-{web,webhooky,x-reader,apple,apple-reader,instagram-reader}`, artifact root `target/d41-10b`, plus `impl-plans/active/d41-10b-clean-imports-services-plugins.md`).
- **Shared Paths**: `[]`
- **Artifact Roots**: `["target/d41-10b"]`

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

- Verify zero remaining `noko_sqlitex::turso` imports across `crates/services/`, `crates/plugins/`, and `bins/`, and every modified crate compiles, passes clippy, and passes fmt with `--locked`.

## 6. Verification Commands

**Authoritative wrapper policy (Round 2)**: Execute every Cargo command below verbatim with `env RUSTC_WRAPPER=` (`sccache` disabled); this explicit `workflowInput` and repository (`mise.toml:31-33`) requirement supersedes any generic Step 6 Fast Verification `sccache` default.

1. `rg -n 'noko_sqlitex::turso' crates/services/ crates/plugins/ bins/` -> exit `1` (zero matches).
2. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-10b cargo check --locked -p noko-tasks -p noko-knowledge -p noko-search -p noko-bot -p noko-orchestrator -p noko-mesh -p noko-adapter -p noko-graphql -p noko-server -p noko-plugin-web-store -p noko-plugin-web-cli -p noko-plugin-webhooky-verify -p noko-plugin-webhooky-cli -p noko-plugin-x-read -p noko-plugin-apple-mail -p noko-plugin-apple-notifications -p noko-web -p noko-webhooky -p noko-x-reader -p noko-apple -p noko-apple-reader -p noko-instagram-reader --all-targets` -> exit `0`.
3. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-10b cargo clippy --locked -p noko-tasks -p noko-knowledge -p noko-search -p noko-bot -p noko-orchestrator -p noko-mesh -p noko-adapter -p noko-graphql -p noko-server -p noko-plugin-web-store -p noko-plugin-web-cli -p noko-plugin-webhooky-verify -p noko-plugin-webhooky-cli -p noko-plugin-x-read -p noko-plugin-apple-mail -p noko-plugin-apple-notifications -p noko-web -p noko-webhooky -p noko-x-reader -p noko-apple -p noko-apple-reader -p noko-instagram-reader --all-targets -- -D warnings` -> exit `0`.
4. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-10b cargo fmt -p noko-tasks -p noko-knowledge -p noko-search -p noko-bot -p noko-orchestrator -p noko-mesh -p noko-adapter -p noko-graphql -p noko-server -p noko-plugin-web-store -p noko-plugin-web-cli -p noko-plugin-webhooky-verify -p noko-plugin-webhooky-cli -p noko-plugin-x-read -p noko-plugin-apple-mail -p noko-plugin-apple-notifications -p noko-web -p noko-webhooky -p noko-x-reader -p noko-apple -p noko-apple-reader -p noko-instagram-reader -- --check` -> exit `0`.

## 7. Completion Criteria

- [ ] `rg -n 'noko_sqlitex::turso' crates/services/ crates/plugins/ bins/` exits `1`.
- [ ] Every modified service, plugin, and binary crate passes `cargo check --locked --all-targets`, `clippy`, and `fmt`; progress log updated.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 1)

- **Blocker**: Wave 1 (`d41-01-foundation-sqlitex-turso`) stopped before generating Cargo verification outputs in repo-root `target/` because `artifactRoots` was empty while `cargo metadata` resolved `target_directory` to `<repo>/target` and `build_directory` to `/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`.
- **Decision**: Authorize the plan-disjoint directory `target/d41-10b` in both `writePaths` and `artifactRoots` (`artifactRoots: ["target/d41-10b"]`), and pass `CARGO_TARGET_DIR=target/d41-10b` on every Cargo verification command in §6.
- **Invariants Preserved**: Verified via `mise exec -- env CARGO_TARGET_DIR=target/test-probe cargo metadata --no-deps --format-version 1` that setting `CARGO_TARGET_DIR` to a plan-local subdirectory under gitignored `target/` retains the configured shared `build_directory` (`/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`) and `CARGO_HOME` untouched, avoids Riela's live `target/TURSO/` logs, and preserves 100% disjoint `writePaths`/`artifactRoots` across parallel waves.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 2)

- **Blocker**: Wave 1 attempt 2 (`d41-01-foundation-sqlitex-turso`) stopped on a conflict between §6 (`env RUSTC_WRAPPER=`) and the generic Step 6 Fast Verification `sccache` default.
- **Decision**: Run all committed Cargo verification commands verbatim with **`env RUSTC_WRAPPER=`** (`sccache` disabled) and **`CARGO_TARGET_DIR=target/d41-10b`** (do NOT enable `sccache`).
- **Rationale & Precedence**: Authoritative `workflowInput.constraints` and `workflowInput.verificationHint` explicitly require `mise exec -- env RUSTC_WRAPPER= cargo ...`, and `mise exec -- sccache --show-stats` resolves `Cache location` to `/Users/taco/gits/tacogips/noko/.mise/cache/sccache` outside this linked worktree. Per `mise.toml:31-33`, empty `RUSTC_WRAPPER=` is the sanctioned mechanism for sandboxed builds and explicitly supersedes the generic Fast Verification `sccache` default.

## Progress Log

- 2026-12-13: Plan authored from accepted `design-docs/specs/design-turso-storage.md` (`D41`).
- 2026-12-13: Revised per `D41-PLAN-03` to include 100% of `d41-03`-owned `noko-adapter`/`noko-graphql`/`noko-server` files, move `src/`/`tests/`/`noko-formal-harness`/`noko-runner` to parallel sibling `d41-10c`, and add `clippy`/`fmt` coverage for every modified crate.
- 2026-12-13: Amended (blocked-wave-scope-or-contract, round 1) to authorize plan-disjoint Cargo target artifact root `target/d41-10b` and pass `CARGO_TARGET_DIR=target/d41-10b` in §6 while preserving shared `build_directory` and `CARGO_HOME`.
- 2026-12-13: Amended (blocked-wave-scope-or-contract, round 2) to confirm all §6 Cargo commands run verbatim with `env RUSTC_WRAPPER=` (`sccache` disabled) and `CARGO_TARGET_DIR=target/d41-10b`, superseding the generic Fast Verification `sccache` default.
