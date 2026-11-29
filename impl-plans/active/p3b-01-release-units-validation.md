# IMPL-03B Wave 1: Release-Units Catalog-Wide Meta Broker Exclusion & D16 Apple Standalone Alignment

**Plan ID**: `p3b-01-release-units-validation`
**Status**: In Progress
**Parent Umbrellas**: `impl-plans/active/p3-plugin-meta-tiktok.md`, `impl-plans/active/p3-apple-macos.md`
**Depends On**: None
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1.4 `IMPL-03B-DR-02`, §2.3, §6.1, §9.2); `design-docs/specs/architecture.md` (§3.8, §7.1); `design-docs/specs/decisions.md` (`D12`, `D14`, `D16`, `D20`)

---

## 1. Intent, Context, and Non-Goals

Align `crates/tooling/noko-release-units` with `IMPL-03B-DR-02` before scaffolding any Phase 3B plugin or Apple crate:
1. Enforce catalog-wide prohibition of `noko-meta-marketing-trusted-head-broker` in `[[actions]]`, `[[events]]`, and `[[startup]]` across **every** official `noko-plugin.toml` manifest (both Meta Marketing and any foreign official plugin manifest) in **both** `validate_workspace_catalog` and `validate_present_workspace_catalog`, while preserving standalone CLI/Homebrew packaging of `bins/noko-meta-marketing-trusted-head-broker` in `packaging/homebrew/units.toml`.
2. Update `validate_present_workspace_catalog` so `crates/plugins/apple/` is recognized as the sole D16 standalone-only directory under `crates/plugins/`: continue unconditionally rejecting `crates/plugins/apple/noko-plugin.toml` ("Apple workflow binding forbidden") in both validators, skip workflow-manifest lookup for `name == "apple"` once absent, and continue rejecting any other unmapped directory under `crates/plugins/`.
3. Add positive and negative regression fixtures in `crates/tooling/noko-release-units/tests/release.rs`.

**Non-Goals**:
- Do NOT edit `Cargo.toml`, `Cargo.lock`, `packaging/homebrew/units.toml` (already contains all 24 units / 59 binaries / 58 formulas / 1 cask), `crates/tooling/noko-archtest/`, `AGENTS.md`, `CLAUDE.md`, `mise.toml`, or `formal/NokoSpec/`.
- Do NOT create any `crates/plugins/*` or `bins/*` directories in this wave.

### Write Ownership

- **writePaths**: `crates/tooling/noko-release-units/src`, `crates/tooling/noko-release-units/tests`, `impl-plans/active/p3b-01-release-units-validation.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `["target", ".mise/cache"]`

---

## 2. Existing Code to Imitate & File-Level Changes

Imitate `crates/tooling/noko-release-units/src/validate.rs:validate_workspace_catalog`, `validate_present_workspace_catalog`, `validate_w3_amend_01_bindings`, and `crates/tooling/noko-release-units/tests/release.rs:workspace_relational_checks`.

### 2.1 `crates/tooling/noko-release-units/src/validate.rs`

1. Define a private constant `const FORBIDDEN_WORKFLOW_EXECUTABLES: &[&str] = &["noko-meta-marketing-trusted-head-broker"];` (or helper `is_forbidden_workflow_executable(exe: &str) -> bool`).
2. In **`validate_workspace_catalog`** (`crates/tooling/noko-release-units/src/validate.rs:161-196`):
   - Inside `for r in p.actions.iter().chain(&p.events).chain(&p.startup)`, check `if is_forbidden_workflow_executable(&r.executable)` and record `ValidationError` (e.g., `format!("forbidden workflow executable {} in plugin {}", r.executable, p.id)`).
   - Keep the existing `plugins_root.join("apple/noko-plugin.toml").exists()` rejection, dangling-executable check, and duplicate-workflow-id check unchanged.
3. In **`validate_present_workspace_catalog`** (`crates/tooling/noko-release-units/src/validate.rs:199-304`):
   - Keep `if plugins_root.join("apple/noko-plugin.toml").exists() { fail(&mut errors, "Apple workflow binding forbidden"); }`.
   - Inside the `plugins_root` directory loop (`let name = entry.file_name()...`): when `name == "apple"`, immediately `continue` (since `apple/noko-plugin.toml` was already rejected above, `crates/plugins/apple/` without a manifest is valid under D16 standalone-only architecture; any other directory without a non-standalone `plugin_dir` entry in `units.toml` still fails with `unmapped plugin {name}`).
   - Inside `for r in p.actions.iter().chain(&p.events).chain(&p.startup)`, reject `is_forbidden_workflow_executable(&r.executable)` with a clear `ValidationError` regardless of which plugin manifest declares it.

### 2.2 `crates/tooling/noko-release-units/tests/release.rs`

Add deterministic fixture tests covering both `validate_workspace_catalog` and `validate_present_workspace_catalog`:
- **Positive standalone broker + ordinary bindings -> Ok**: Fixture containing `bins/noko-meta-marketing-trusted-head-broker`, `bins/noko-meta-marketing-reader`, `bins/noko-x-reader`, valid `meta-marketing/noko-plugin.toml` (binding only reader/writer/deleter), and valid `x/noko-plugin.toml` -> passes both validators.
- **Positive D16 standalone `crates/plugins/apple/` without manifest -> Ok**: Fixture containing `crates/plugins/apple/core/` (no `apple/noko-plugin.toml`) -> passes both `validate_workspace_catalog` and `validate_present_workspace_catalog`.
- **Negative `crates/plugins/apple/noko-plugin.toml` -> Err**: Adding `apple/noko-plugin.toml` fails both validators with `"Apple workflow binding forbidden"`.
- **Negative Meta manifest binds broker (`actions`, `events`, `startup`) -> Err**: With `bins/noko-meta-marketing-trusted-head-broker` present, binding it in `[[actions]]`, `[[events]]`, or `[[startup]]` of `crates/plugins/meta-marketing/noko-plugin.toml` fails BOTH `validate_workspace_catalog` and `validate_present_workspace_catalog`.
- **Negative foreign manifest binds broker (`actions`, `events`, `startup`) -> Err**: With `bins/noko-meta-marketing-trusted-head-broker` present, binding it in `[[actions]]`, `[[events]]`, or `[[startup]]` of a foreign manifest (`crates/plugins/x/noko-plugin.toml`) fails BOTH `validate_workspace_catalog` and `validate_present_workspace_catalog`.
- **Negative unknown directory under `crates/plugins/` -> Err**: Creating `crates/plugins/unknown-plugin/` without a matching `units.toml` entry still fails `validate_present_workspace_catalog`.

---

## 3. Key Invariants & Pitfalls

- Do NOT weaken `noko-meta-marketing` unit validation in `validate_manifest`: `noko-meta-marketing-trusted-head-broker` remains a required shipped standalone binary and Homebrew formula in `packaging/homebrew/units.toml`.
- Do NOT introduce ambient `std::env` calls in `crates/tooling/noko-release-units/src/` (`noko-archtest` `EnvIsolation`).
- Keep every `.rs` file strictly `< 1000` lines; inherit `unsafe_code = "forbid"`; zero `"gateway"` in user-facing descriptions.

---

## 4. Verification & Completion Criteria

Run in foreground:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-release-units -- --check` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-release-units --all-targets --locked -- -D warnings` -> exit 0, zero warnings.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-release-units --locked` -> exit 0, all existing + new broker/apple fixtures pass.

- [x] Both `validate_workspace_catalog` and `validate_present_workspace_catalog` enforce catalog-wide Meta broker exclusion across `actions`, `events`, and `startup`.
- [x] `validate_present_workspace_catalog` accepts `crates/plugins/apple/` without `noko-plugin.toml` while both validators reject `crates/plugins/apple/noko-plugin.toml`.
- [x] All positive and negative regression fixtures pass under `--locked`; Progress Log updated below.

---

## Progress Log

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B` Wave 1.

### Session: 2026-11-29 — implementation
- Implemented catalog-wide broker exclusion and D16 Apple directory handling in both validators, with positive and negative regression fixtures.
- Offline scoped fmt and locked Clippy passed; locked nextest passed 6 tests. Logs are under `tmp/impl-03b-p3b-plugins-social-web-apple/p3b-01-release-units-validation/`.
- Formal review and workflow finalization remain downstream.
