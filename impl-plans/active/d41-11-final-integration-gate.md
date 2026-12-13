# Implementation Plan: D41-11 Remove Temporary Facade Alias and Final Integration Gate

- **Plan ID**: `d41-11-final-integration-gate`
- **Status**: `Ready`
- **Wave**: `6`
- **Depends On**: `["d41-10a-clean-imports-core", "d41-10b-clean-imports-services-plugins", "d41-10c-clean-imports-root-and-harness"]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-13`
- **Design References**:
  - `design-docs/specs/design-turso-storage.md` (§1.4, §6.2 Wave 5, §7)
  - `design-docs/specs/decisions.md` (`D41`)
- **Related Plans**:
  - **Depends On**: `d41-10a-clean-imports-core.md`, `d41-10b-clean-imports-services-plugins.md`, `d41-10c-clean-imports-root-and-harness.md`
- **Write Paths**:
  - `crates/foundation/noko-sqlitex/src/lib.rs`
  - `impl-plans/README.md`
  - `target/d41-11`
  - `impl-plans/active/d41-11-final-integration-gate.md`
- **Shared Paths**: `[]`
- **Artifact Roots**: `["target/d41-11"]`

## 1. Intent & Repository Context

After `d41-10a`, `d41-10b`, and `d41-10c` canonicalize every consumer import to top-level `noko_sqlitex::*`, this final tiny plan removes the temporary 1-line `pub use crate as turso;` compatibility alias from `crates/foundation/noko-sqlitex/src/lib.rs`, updates `impl-plans/README.md` status rows for `D41`, and executes the complete §7 Final Integration Gate.

## 2. Non-Goals & Forbidden Changes

- Do NOT run `--workspace` tests or `--release` builds (only `cargo check --workspace`, targeted/crate nextest, `noko-archtest`, `cargo audit`, `cargo deny check`, and exact `rg` scans per §7).
- Do NOT push to git remote (`gitPush: false`) or add exclusions to the literal `rg` scans.

## 3. Target Files, Exact Symbols & Signatures

- `crates/foundation/noko-sqlitex/src/lib.rs`: delete the temporary `pub use crate as turso;` alias line.
- `impl-plans/README.md`: update `d41-01`..`d41-11` status entries to reflect implementation completion.

## 4. Key Pitfalls & What Not To Do

- Do NOT ignore non-zero scanner errors (`exit 2`); confirm BOTH `rg` commands return exact exit code `1` (zero matches, zero errors).
- Do NOT skip `noko-archtest` `core_isolation` — it proves both legacy SQLite and Turso isolation bans loaded from `testdata/archtest/storage-isolation-bans.toml` remain active.

## 5. Test Cases

- Full §7 Final Integration Gate: literal `rg` scans, `noko-archtest` (`core_isolation` + full crate), `noko-sqlitex` nextest, `cargo check --workspace --locked`, `cargo audit`, and `cargo deny check advisories bans licenses sources`.

## 6. Verification Commands

**Authoritative wrapper policy (Round 2)**: Execute every Cargo command below verbatim with `env RUSTC_WRAPPER=` (`sccache` disabled); this explicit `workflowInput` and repository (`mise.toml:31-33`) requirement supersedes any generic Step 6 Fast Verification `sccache` default.

Run in the foreground with symlink-free `REAL_TMP`:

1. `rg -ni 'rusqlite' crates/ src/ tests/` -> MUST exit `1` (zero matches, zero error).
2. `rg -n 'rusqlite|libsqlite3-sys|sqlite-plugin' Cargo.toml Cargo.lock` -> MUST exit `1` (zero matches, zero error).
3. `rg -n 'noko_sqlitex::turso' crates/ src/ bins/ tests/` -> MUST exit `1` (zero matches, zero error).
4. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-11 cargo nextest run --locked -p noko-archtest -E 'test(core_isolation)'` -> exit `0`.
5. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-11 cargo nextest run --locked -p noko-archtest -p noko-sqlitex` -> exit `0`.
6. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-11 cargo clippy --locked -p noko-sqlitex --all-targets -- -D warnings` -> exit `0`.
7. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-11 cargo fmt -p noko-sqlitex -- --check` -> exit `0`.
8. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-11 cargo check --locked --workspace` -> exit `0`.
9. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-11 cargo audit` -> exit `0`.
10. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-11 cargo deny check advisories bans licenses sources` -> exit `0`.

## 7. Completion Criteria

- [ ] Temporary `pub use crate as turso;` removed from `crates/foundation/noko-sqlitex/src/lib.rs`.
- [ ] All three `rg` scans exit `1` with zero matches; `noko-archtest`, `noko-sqlitex`, `cargo check --locked --workspace`, `cargo audit`, and `cargo deny check` exit `0`.
- [ ] `impl-plans/README.md` and progress log updated.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 1)

- **Blocker**: Wave 1 (`d41-01-foundation-sqlitex-turso`) stopped before generating Cargo verification outputs in repo-root `target/` because `artifactRoots` was empty while `cargo metadata` resolved `target_directory` to `<repo>/target` and `build_directory` to `/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`.
- **Decision**: Authorize the plan-disjoint directory `target/d41-11` in both `writePaths` and `artifactRoots` (`artifactRoots: ["target/d41-11"]`), and pass `CARGO_TARGET_DIR=target/d41-11` on every Cargo verification command in §6.
- **Invariants Preserved**: Verified via `mise exec -- env CARGO_TARGET_DIR=target/test-probe cargo metadata --no-deps --format-version 1` that setting `CARGO_TARGET_DIR` to a plan-local subdirectory under gitignored `target/` retains the configured shared `build_directory` (`/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`) and `CARGO_HOME` untouched, avoids Riela's live `target/TURSO/` logs, and preserves 100% disjoint `writePaths`/`artifactRoots` across parallel waves.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 2)

- **Blocker**: Wave 1 attempt 2 (`d41-01-foundation-sqlitex-turso`) stopped on a conflict between §6 (`env RUSTC_WRAPPER=`) and the generic Step 6 Fast Verification `sccache` default.
- **Decision**: Run all committed Cargo verification commands verbatim with **`env RUSTC_WRAPPER=`** (`sccache` disabled) and **`CARGO_TARGET_DIR=target/d41-11`** (do NOT enable `sccache`).
- **Rationale & Precedence**: Authoritative `workflowInput.constraints` and `workflowInput.verificationHint` explicitly require `mise exec -- env RUSTC_WRAPPER= cargo ...`, and `mise exec -- sccache --show-stats` resolves `Cache location` to `/Users/taco/gits/tacogips/noko/.mise/cache/sccache` outside this linked worktree. Per `mise.toml:31-33`, empty `RUSTC_WRAPPER=` is the sanctioned mechanism for sandboxed builds and explicitly supersedes the generic Fast Verification `sccache` default.

## Progress Log

- 2026-12-13: Plan authored from accepted `design-docs/specs/design-turso-storage.md` (`D41`).
- 2026-12-13: Revised per `D41-PLAN-01` and `D41-PLAN-03` to depend on `d41-10c-clean-imports-root-and-harness` and include `tests/` in both `rg` verification scans.
- 2026-12-13: Amended (blocked-wave-scope-or-contract, round 1) to authorize plan-disjoint Cargo target artifact root `target/d41-11` and pass `CARGO_TARGET_DIR=target/d41-11` in §6 while preserving shared `build_directory` and `CARGO_HOME`.
- 2026-12-13: Amended (blocked-wave-scope-or-contract, round 2) to confirm all §6 Cargo commands run verbatim with `env RUSTC_WRAPPER=` (`sccache` disabled) and `CARGO_TARGET_DIR=target/d41-11`, superseding the generic Fast Verification `sccache` default.
