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
- **Write Paths**: See manifest `plans[d41-10b-clean-imports-services-plugins].writePaths` (exact validated set covering `crates/services/noko-{tasks,knowledge,search,bot,orchestrator,mesh}/{src,tests}`, ALL `d41-03`-owned files in `crates/services/{noko-adapter,noko-graphql,noko-server}` including `crates/services/noko-graphql/tests/handover_disk/helpers.rs`, `crates/plugins/{web,webhooky,x/read,apple}` source/test dirs, and `bins/noko-{web,webhooky,x-reader,apple,apple-reader,instagram-reader}`, plus `impl-plans/active/d41-10b-clean-imports-services-plugins.md`).
- **Shared Paths**: `[]`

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

1. `rg -n 'noko_sqlitex::turso' crates/services/ crates/plugins/ bins/` -> exit `1` (zero matches).
2. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo check --locked -p noko-tasks -p noko-knowledge -p noko-search -p noko-bot -p noko-orchestrator -p noko-mesh -p noko-adapter -p noko-graphql -p noko-server -p noko-plugin-web-store -p noko-plugin-web-cli -p noko-plugin-webhooky-verify -p noko-plugin-webhooky-cli -p noko-plugin-x-read -p noko-plugin-apple-mail -p noko-plugin-apple-notifications -p noko-web -p noko-webhooky -p noko-x-reader -p noko-apple -p noko-apple-reader -p noko-instagram-reader --all-targets` -> exit `0`.
3. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo clippy --locked -p noko-tasks -p noko-knowledge -p noko-search -p noko-bot -p noko-orchestrator -p noko-mesh -p noko-adapter -p noko-graphql -p noko-server -p noko-plugin-web-store -p noko-plugin-web-cli -p noko-plugin-webhooky-verify -p noko-plugin-webhooky-cli -p noko-plugin-x-read -p noko-plugin-apple-mail -p noko-plugin-apple-notifications -p noko-web -p noko-webhooky -p noko-x-reader -p noko-apple -p noko-apple-reader -p noko-instagram-reader --all-targets -- -D warnings` -> exit `0`.
4. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo fmt -p noko-tasks -p noko-knowledge -p noko-search -p noko-bot -p noko-orchestrator -p noko-mesh -p noko-adapter -p noko-graphql -p noko-server -p noko-plugin-web-store -p noko-plugin-web-cli -p noko-plugin-webhooky-verify -p noko-plugin-webhooky-cli -p noko-plugin-x-read -p noko-plugin-apple-mail -p noko-plugin-apple-notifications -p noko-web -p noko-webhooky -p noko-x-reader -p noko-apple -p noko-apple-reader -p noko-instagram-reader -- --check` -> exit `0`.

## 7. Completion Criteria

- [ ] `rg -n 'noko_sqlitex::turso' crates/services/ crates/plugins/ bins/` exits `1`.
- [ ] Every modified service, plugin, and binary crate passes `cargo check --locked --all-targets`, `clippy`, and `fmt`; progress log updated.

## Progress Log

- 2026-12-13: Plan authored from accepted `design-docs/specs/design-turso-storage.md` (`D41`).
- 2026-12-13: Revised per `D41-PLAN-03` to include 100% of `d41-03`-owned `noko-adapter`/`noko-graphql`/`noko-server` files, move `src/`/`tests/`/`noko-formal-harness`/`noko-runner` to parallel sibling `d41-10c`, and add `clippy`/`fmt` coverage for every modified crate.
