# Implementation Plan: D41-11 Remove Temporary Facade Alias and Final Integration Gate

- **Plan ID**: `d41-11-final-integration-gate`
- **Status**: `Ready`
- **Wave**: `6`
- **Depends On**: `["d41-10c-clean-imports-root-and-harness"]`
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
  - `target`
  - `impl-plans/active/d41-11-final-integration-gate.md`
- **Shared Paths**: `[]`
- **Artifact Roots**: `["target"]`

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

**Authoritative wrapper policy**: Execute every Cargo command below verbatim with `--offline --locked`, `env RUSTC_WRAPPER=` (`sccache` disabled); do NOT override `CARGO_TARGET_DIR`, `CARGO_HOME`, or Cargo's shared `build_directory` (Cargo and nextest may write anywhere under the authorized `target` directory, including `target/tmp`, in this serial wave).

Run in the foreground with symlink-free `REAL_TMP="$(cd -P -- "${TMPDIR:-/tmp}" && pwd -P)"`:

1. `sh -c 'rg -ni "rusqlite" crates/ src/ tests/; rc=$?; [ "$rc" -eq 1 ]'` -> exit `0` (zero matches, zero error).
2. `sh -c 'rg -n "rusqlite|libsqlite3-sys|sqlite-plugin" Cargo.toml Cargo.lock; rc=$?; [ "$rc" -eq 1 ]'` -> exit `0` (zero matches, zero error).
3. `sh -c 'rg -n "noko_sqlitex::turso" crates/ src/ bins/ tests/; rc=$?; [ "$rc" -eq 1 ]'` -> exit `0` (zero matches, zero error).
4. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= cargo nextest run --offline --locked -p noko-sqlitex --test turso_compat` -> exit `0` (30 probe tests pass).
5. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= cargo nextest run --offline --locked -p noko-archtest -E 'test(core_isolation)'` -> exit `0`.
6. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= cargo nextest run --offline --locked -p noko-archtest -p noko-sqlitex` -> exit `0`.
7. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo clippy --offline --locked -p noko-sqlitex --all-targets -- -D warnings` -> exit `0`.
8. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo fmt -p noko-sqlitex -- --check` -> exit `0`.
9. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo check --offline --locked --workspace` -> exit `0`.
10. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo audit --no-fetch` -> exit `0`.
11. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo deny --offline check advisories bans licenses sources` -> exit `0`.

## 7. Completion Criteria

- [ ] Temporary `pub use crate as turso;` removed from `crates/foundation/noko-sqlitex/src/lib.rs`.
- [ ] All three `rg` scans exit `1` with zero matches; 30-test `turso_compat`, `noko-archtest`, `noko-sqlitex`, `cargo check --offline --locked --workspace`, `cargo audit --no-fetch`, and `cargo deny --offline check` exit `0`.
- [ ] `design-docs/specs/dependencies.md`, `impl-plans/README.md`, and progress log updated.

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

- 2026-12-13: Plan authored and amended (round 1 `target/d41-11`, round 2 `env RUSTC_WRAPPER=`) during Run 1.
- 2026-12-14: Revised for Run 2 against accepted `design-docs/specs/design-turso-storage.md` (commit `543569e9457caa3c910bba7daec12768e380e5c3`): added `design-docs/specs/dependencies.md` to `writePaths` for final post-removal record, added explicit `--test turso_compat` gate, and added `--offline` / `--no-fetch` verification flags.
- 2026-12-14 (blocked-wave-scope-or-contract, round 1): Removed `CARGO_TARGET_DIR=target/d41-11`, authorized default Cargo output artifactRoots (`target/debug`, `target/nextest`, `target/CACHEDIR.TAG`), and serialized `dependsOn` (`["d41-10c-clean-imports-root-and-harness"]`) to resolve Step 6 build-output conflict.

- 2026-12-14 (architect, outside the workflow amendment budget): Every wave blocked because Cargo and nextest write outside the narrow artifact roots (for example `target/tmp` for integration tests). Replaced the `target/debug`, `target/nextest`, `target/CACHEDIR.TAG` artifact roots and write paths with the whole `target` directory for all D41 plans. Build output under `target/` is regenerable and is never committed. The 30-test compatibility probe suite (`cargo nextest run --offline -p noko-sqlitex --test turso_compat`) passed when the architect ran it.
