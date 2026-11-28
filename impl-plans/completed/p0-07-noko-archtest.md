# IMPL-00A Wave 3: noko-archtest Implementation Plan

**Plan ID**: `p0-07-noko-archtest`
**Status**: Completed (Wave 3 — Accepted in IMPL-00A)
**Parent Umbrella**: `impl-plans/active/p0-foundation-workspace.md`
**Depends On**: `p0-01-workspace-buildinfo-clock`, `p0-02-noko-redact`, `p0-03-noko-fsafe`, `p0-04-noko-flock`, `p0-05-noko-httpx`, `p0-06-noko-retry`
**Design Reference**: `design-docs/specs/architecture.md` (§§1.2, 2, 3.8); `design-docs/specs/dependencies.md` (§1); `design-docs/specs/decisions.md` (`D12`, `D19`, `D20`)

---

## 1. Intent, Context, and Ownership

Implement `crates/tooling/noko-archtest`, the automated architectural boundary verifier enforcing all 7 workspace invariants against both the live Phase 0 workspace (now populated with all 7 Foundation crates plus the transitional root package) and synthetic violation fixtures.

`Cargo.toml` (`[lints] workspace = true`, `unsafe_code = "forbid"`) and `Cargo.lock` are pre-scaffolded and frozen by Wave 1 (`p0-01-workspace-buildinfo-clock`). This worker touches ONLY `noko-archtest` source/test files and its own progress log.

### Write Ownership

- **writePaths**: `crates/tooling/noko-archtest/src`, `crates/tooling/noko-archtest/tests`, `impl-plans/active/p0-07-noko-archtest.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache` (gitignored Cargo/rustc/mise build and cache outputs)

### Non-Goals and Forbidden Actions

- Do NOT modify root `Cargo.toml`, `Cargo.lock`, `crates/tooling/noko-archtest/Cargo.toml`, any Foundation crate, `AGENTS.md`, `CLAUDE.md`, `mise.toml`, or `formal/NokoSpec/`.
- Do NOT use `unsafe` (`unsafe_code = "forbid"`).
- Do NOT call `std::env::var*` in `src/` (accept workspace root as an explicit `&Path` argument; locate live workspace root in `tests/boundaries.rs` via `Path::new(env!("CARGO_MANIFEST_DIR"))`).

---

## 2. Repository Patterns to Follow

- Accepted incremental-phase boundary contract: `design-docs/specs/architecture.md:300-310` (Rules 1–7, absent later-phase trees, Rule 4 allowlist, Rule 5 root library + exclusions, Rule 7 root + member file length limit).
- Pre-scaffolded manifest: `crates/tooling/noko-archtest/Cargo.toml`.
- Coding standards: `.claude/skills/rust-coding-standards/SKILL.md` (every file strictly `< 1000` lines).

---

## 3. Deliverables and Contracts

### Files

- `crates/tooling/noko-archtest/src/lib.rs`: `ArchViolation`, `RuleId`, `ArchConfig`, `check_workspace(root: &Path) -> anyhow::Result<Vec<ArchViolation>>`.
- `crates/tooling/noko-archtest/src/metadata.rs`: `WorkspaceGraph` loader over `cargo_metadata` plus pure in-memory graph constructor for fast synthetic fixture tests.
- `crates/tooling/noko-archtest/src/rules.rs`: Rules 1–4 graph and manifest lint checkers (`foundation_deps`, `tier_isolation`, `plugin_loose_coupling`, `unsafe_code_boundary`).
- `crates/tooling/noko-archtest/src/scan.rs`: Rules 5–7 filesystem scanners (`env_isolation`, `no_gateway_user_surface`, `file_line_limit`).
- `crates/tooling/noko-archtest/tests/boundaries.rs`: live workspace pass test + synthetic rejection fixtures for all 7 rules (including transitional root package cases).

### Enforced 7 Rules

1. **Foundation acyclicity & zero upward deps (`RuleId::FoundationDeps`)**: Workspace packages under `crates/foundation/*` depend on NO workspace package outside `crates/foundation/*`, and intra-foundation edges are strictly limited to `noko-kinko -> noko-procrun`, `noko-httpx -> noko-clock`, and `noko-retry -> noko-clock`.
2. **Compile-time tier isolation (`RuleId::TierIsolation`)**: For tiered binaries under `bins/noko-*`, lower-tier binaries have zero transitive dependency on higher-tier crates (extensible tier table; vacuously clean when `bins/` is absent in Phase 0, enforced on synthetic graphs).
3. **D20 plugin loose coupling (`RuleId::PluginCoupling`)**: Packages under `crates/plugins/*` never depend on `crates/core/*`, `crates/services/*`, `crates/app/*`, or `crates/desktop/*`, and `crates/services/*` never depend on `crates/plugins/*` (vacuously clean when absent in Phase 0, enforced on synthetic graphs).
4. **Canonical `unsafe_code` lint boundary (`RuleId::UnsafeCodeBoundary`)**: Every regular workspace crate (including the transitional root package) must inherit `unsafe_code = "forbid"` (via `[lints] workspace = true` with root `[workspace.lints.rust] unsafe_code = "forbid"`, or explicit `unsafe_code = "forbid"`); ONLY the five canonical audited bridge crates (`noko-fsafe`, `noko-flock`, `noko-procrun`, `noko-plugin-apple`, `noko-desktop`) may set `unsafe_code = "deny"` (or remain on `"forbid"`). Zero crates may set `"allow"`/`"warn"` or contain `#![allow(unsafe_code)]` in any `.rs` file.
5. **Environment isolation (`RuleId::EnvIsolation`)**: Zero `std::env::var`, `std::env::var_os`, `std::env::vars`, `std::env::vars_os`, or `std::env::set_var` calls in runtime library source trees under `crates/**/src/**/*.rs` AND the retained transitional root runtime library (`src/lib.rs` and any root library modules under `src/`, excluding binary entrypoint `src/main.rs`). Explicitly excludes compile-time `build.rs` scripts (such as `noko-buildinfo/build.rs` reading `TARGET`), integration `tests/`, and configured composition-root/env-adapter modules.
6. **D12 user-facing `"gateway"` ban (`RuleId::GatewayBan`)**: Zero case-insensitive occurrences of `"gateway"` in `noko-buildinfo` version strings, user-facing CLI help strings, or `packaging/homebrew/units.toml` descriptions (when `units.toml` exists; vacuously clean when absent in Phase 0, enforced on synthetic fixtures).
7. **File length limit (`RuleId::FileLengthLimit`)**: Every `.rs` file strictly `< 1000` lines across `crates/`, `bins/`, and retained transitional root package sources (`src/lib.rs`, `src/main.rs`, and any modules under `src/`).

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - Do NOT treat absent Phase 3–9 directories (`bins/`, `crates/plugins/`, `packaging/homebrew/units.toml`) as errors on the live Phase 0 workspace.
  - Do NOT falsely flag `crates/foundation/noko-buildinfo/build.rs` reading `TARGET` or `crates/foundation/noko-flock/tests/flock_cross_process.rs` under Rule 5.
  - DO flag `std::env::var` in transitional root `src/lib.rs` (and root library modules under `src/`) under Rule 5, and DO flag 1000-line files in `src/lib.rs` or `src/main.rs` under Rule 7!
  - Do NOT flag `noko-archtest`'s own Rule 6 string literals/tests as a D12 violation (scope Rule 6 to user-facing CLI/version/units metadata, not archtest rule definitions).
  - **Comment- and string-literal-aware scanning for Rules 4 and 5**: Rule 4 (`#![allow(unsafe_code)]`) and Rule 5 (`std::env::var*`) source scanners MUST strip or ignore Rust comments (`//`, `/* ... */`) and string literals (normal, raw `r#"..."#`, byte/c-string literals) so they match actual code/attribute tokens rather than raw substrings—avoiding false positives on `noko-archtest`'s own pattern literals in `crates/tooling/noko-archtest/src/{rules,scan}.rs` and synthetic fixture strings in `crates/tooling/noko-archtest/tests/boundaries.rs`. Do NOT exempt `crates/tooling/noko-archtest/src/` wholesale from Rule 4 or Rule 5.
- **Test cases (input -> expected)**:
  - Live Phase 0 workspace (`check_workspace(repo_root)`) -> `Ok(vec![])` (zero violations across all 7 rules, confirming `noko-buildinfo/build.rs`, `noko-fsafe`/`noko-flock` `deny`, root `src/lib.rs` + `src/main.rs`, `noko-archtest`'s own pattern strings, and all 8 crates pass).
  - Synthetic Rule 1 violation: foundation crate depending on a non-foundation crate or unauthorized intra-foundation edge -> `RuleId::FoundationDeps` naming violating crate.
  - Synthetic Rule 2 violation: reader binary depending transitively on writer crate -> `RuleId::TierIsolation` naming binary and forbidden dep.
  - Synthetic Rule 3 violation: `crates/plugins/x` depending on `crates/core/noko-runner`, and `crates/services/noko-plugin` depending on `crates/plugins/x` -> `RuleId::PluginCoupling`.
  - Synthetic Rule 4 violation: non-bridge crate with `unsafe_code = "deny"`, or any crate containing actual code attribute `#![allow(unsafe_code)]` -> `RuleId::UnsafeCodeBoundary`; a string literal or comment containing `"#![allow(unsafe_code)]"` -> zero false positives.
  - Synthetic Rule 5 violation: actual `std::env::var(...)` call in `crates/foundation/foo/src/lib.rs` -> `RuleId::EnvIsolation`; actual `std::env::var(...)` and actual `std::env::vars_os()` calls in root `src/lib.rs` -> `RuleId::EnvIsolation`; string literal or comment containing `"std::env::var"` or `"std::env::vars_os"` in library code -> zero false positives; `std::env::var("TARGET")` in `build.rs` -> allowed (no violation).
  - Synthetic Rule 6 violation: `"gateway"` in `packaging/homebrew/units.toml` description or `noko-buildinfo` version text -> `RuleId::GatewayBan`.
  - Synthetic Rule 7 violation: 1000-line `.rs` file in `crates/foundation/foo/src/big.rs` -> `RuleId::FileLengthLimit`; 1000-line root `src/main.rs` and `src/lib.rs` -> `RuleId::FileLengthLimit`.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-archtest --lib --locked` -> library compiles cleanly without `[dev-dependencies]` unification.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-archtest -- --check` -> formatting clean.
- `CARGO_TERM_QUIET=true cargo clippy -p noko-archtest --all-targets --locked -- -D warnings` -> zero warnings.
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest --locked` -> live workspace check and all 7 synthetic violation test suites pass.

### Completion Criteria

- [x] All 7 rules implemented in `crates/tooling/noko-archtest/src/{lib,metadata,rules,scan}.rs`
- [x] Live Phase 0 workspace passes all 7 rules cleanly; every synthetic violation fixture (including root `src/lib.rs` Rule 5 and root `src/main.rs`/`src/lib.rs` Rule 7) is rejected with clear diagnostics
- [x] Every file strictly `< 1000` lines; zero `unsafe`; zero `std::env` in `src/`; `fmt`, `clippy`, `nextest` exit `0`; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-28 (Step 4 Plan Creation)
- Plan authored for Wave 3 execution after Waves 1–2, synchronized with Step 3 finding `IMPL00A-DES-02`.

### Session: 2026-11-28 (Step 4 Plan Reconciliation)
- Added `std::env::vars_os` to Rule 5 (`RuleId::EnvIsolation`) with real-call rejection fixture and literal-only control (`IMPL00A-DES-ARCHTEST-VARS-OS`), and declared `artifactRoots: ["target", ".mise/cache"]`.

### Session: 2026-11-28 (Step 6 Implementation)
- Implemented all seven checks and live and synthetic fixtures, including root source and lexical controls.
- Scoped check, format, clippy, and nextest gates passed; nextest ran 7 tests with 7 passing. Complete logs are in `tmp/impl-00a-p0-foundation-part-a/p0-07-noko-archtest/final-v3-{check,fmt,clippy,nextest}.log`.
- Formal test integrity, adversarial, and integration reviews remain downstream.

### Session: 2026-11-28 (Test Integrity Revision)
- Addressed `ARCHTEST-TI-001` by recognizing character and byte literals without confusing lifetimes, with regression fixtures for lexical controls and Rules 4–6.
- Addressed `ARCHTEST-TI-002` with exact graph and environment violation counts and diagnostic assertions.
- All four scoped gates passed; nextest ran 9 tests with 9 passing. Logs: `tmp/impl-00a-p0-foundation-part-a/p0-07-noko-archtest/ti-final-{check,fmt,clippy,nextest}.log`. Independent review remains downstream.

### Session: 2026-11-28 (Adversarial Revision)
- Addressed `ARCHTEST-ADV-001` by deriving package paths from the metadata workspace root and testing noncanonical and symlinked roots.
- Addressed `ARCHTEST-ADV-002` with comment- and literal-aware environment import and turbofish detection, including unused prohibited imports and negative controls.
- All four scoped gates passed; nextest ran 12 tests with 12 passing. Logs: `tmp/impl-00a-p0-foundation-part-a/p0-07-noko-archtest/adv-final-v2-{check,fmt,clippy,nextest}.log`. Independent review remains downstream.
