# Implementation Plan: D41-11 Remove Temporary Facade Alias and Final Integration Gate

- **Plan ID**: `d41-11-final-integration-gate`
- **Status**: `Ready`
- **Wave**: `6`
- **Depends On**: `["d41-10a-clean-imports-core", "d41-10b-clean-imports-services-plugins", "d41-10c-clean-imports-root-and-harness"]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-14`
- **Design References**:
  - `design-docs/specs/design-turso-storage.md` (§1.4, §6.2 Wave 5, §7)
  - `design-docs/specs/dependencies.md` (§2.2)
  - `design-docs/specs/decisions.md` (`D41`)
- **Related Plans**:
  - **Depends On**: `d41-10a-clean-imports-core.md`, `d41-10b-clean-imports-services-plugins.md`, `d41-10c-clean-imports-root-and-harness.md`
- **Write Paths**:
  - `crates/foundation/noko-sqlitex/src/lib.rs`
  - `design-docs/specs/dependencies.md`
  - `impl-plans/README.md`
  - `target/d41-11`
  - `impl-plans/active/d41-11-final-integration-gate.md`
- **Shared Paths**: `[]`
- **Artifact Roots**: `["target/d41-11"]`

## 1. Intent & Repository Context

After `d41-10a`, `d41-10b`, and `d41-10c` canonicalize every consumer import to top-level `noko_sqlitex::*`, this final tiny plan removes the temporary 1-line `pub use crate as turso;` compatibility alias from `crates/foundation/noko-sqlitex/src/lib.rs`, updates `design-docs/specs/dependencies.md` §2.2 to record completed removal of `rusqlite`/`libsqlite3-sys`/`sqlite-plugin` alongside pinned `turso = "=0.8.4"`, updates `impl-plans/README.md` status rows for `D41`, and executes the complete §7 Final Integration Gate.

## 2. Non-Goals & Forbidden Changes

- Do NOT run `--workspace` tests or `--release` builds (only `cargo check --offline --locked --workspace`, targeted/crate nextest including `--test turso_compat`, `noko-archtest`, `cargo audit --no-fetch`, `cargo deny --offline check`, and exact `rg` scans per §7).
- Do NOT push to git remote (`gitPush: false`) or add exclusions to the literal `rg` scans.

## 3. Target Files, Exact Symbols & Signatures

- `crates/foundation/noko-sqlitex/src/lib.rs`: delete the temporary `pub use crate as turso;` alias line.
- `design-docs/specs/dependencies.md` (§2.2 `Embedded SQL storage` row): update the final sentence from temporary Waves 0–4 coexistence wording to record completed removal of `rusqlite`, `libsqlite3-sys`, `sqlite-plugin`, and direct workspace `bindgen = "=0.72.1"` from `Cargo.toml` and `Cargo.lock` with pinned `turso = "=0.8.4"` (`pure-rust-crypto`) as the sole embedded SQL engine.
- `impl-plans/README.md`: update `d41-01`..`d41-11` status entries to reflect implementation completion.

## 4. Key Pitfalls & What Not To Do

- Do NOT ignore non-zero scanner errors (`exit 2`); confirm ALL THREE `rg` commands return exact exit code `1` (zero matches, zero errors).
- Do NOT skip `noko-archtest` `core_isolation` or `noko-sqlitex --test turso_compat` — they prove both legacy SQLite and Turso isolation bans loaded from `testdata/archtest/storage-isolation-bans.toml` and all 30 compatibility probes remain green after full removal.

## 5. Test Cases

- Full §7 Final Integration Gate: literal `rg` scans, 30-test `turso_compat`, `noko-archtest` (`core_isolation` + full crate), `noko-sqlitex` nextest, `cargo check --offline --locked --workspace`, `cargo audit --no-fetch`, and `cargo deny --offline check advisories bans licenses sources`.

## 6. Verification Commands

**Authoritative wrapper policy**: Execute every Cargo command below verbatim with `--offline --locked`, `env RUSTC_WRAPPER=` (`sccache` disabled), and `CARGO_TARGET_DIR=target/d41-11`.

Run in the foreground with symlink-free `REAL_TMP="$(cd -P -- "${TMPDIR:-/tmp}" && pwd -P)"`:

1. `sh -c 'rg -ni "rusqlite" crates/ src/ tests/; rc=$?; [ "$rc" -eq 1 ]'` -> exit `0` (zero matches, zero error).
2. `sh -c 'rg -n "rusqlite|libsqlite3-sys|sqlite-plugin" Cargo.toml Cargo.lock; rc=$?; [ "$rc" -eq 1 ]'` -> exit `0` (zero matches, zero error).
3. `sh -c 'rg -n "noko_sqlitex::turso" crates/ src/ bins/ tests/; rc=$?; [ "$rc" -eq 1 ]'` -> exit `0` (zero matches, zero error).
4. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-11 cargo nextest run --offline --locked -p noko-sqlitex --test turso_compat` -> exit `0` (30 probe tests pass).
5. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-11 cargo nextest run --offline --locked -p noko-archtest -E 'test(core_isolation)'` -> exit `0`.
6. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-11 cargo nextest run --offline --locked -p noko-archtest -p noko-sqlitex` -> exit `0`.
7. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-11 cargo clippy --offline --locked -p noko-sqlitex --all-targets -- -D warnings` -> exit `0`.
8. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-11 cargo fmt -p noko-sqlitex -- --check` -> exit `0`.
9. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-11 cargo check --offline --locked --workspace` -> exit `0`.
10. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-11 cargo audit --no-fetch` -> exit `0`.
11. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-11 cargo deny --offline check advisories bans licenses sources` -> exit `0`.

## 7. Completion Criteria

- [ ] Temporary `pub use crate as turso;` removed from `crates/foundation/noko-sqlitex/src/lib.rs`.
- [ ] All three `rg` scans exit `1` with zero matches; 30-test `turso_compat`, `noko-archtest`, `noko-sqlitex`, `cargo check --offline --locked --workspace`, `cargo audit --no-fetch`, and `cargo deny --offline check` exit `0`.
- [ ] `design-docs/specs/dependencies.md`, `impl-plans/README.md`, and progress log updated.

## Progress Log

- 2026-12-13: Plan authored and amended (round 1 `target/d41-11`, round 2 `env RUSTC_WRAPPER=`) during Run 1.
- 2026-12-14: Revised for Run 2 against accepted `design-docs/specs/design-turso-storage.md` (commit `543569e9457caa3c910bba7daec12768e380e5c3`): added `design-docs/specs/dependencies.md` to `writePaths` for final post-removal record, added explicit `--test turso_compat` gate, and added `--offline` / `--no-fetch` verification flags.
