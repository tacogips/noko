# IMPL-00B Wave 2: packaging/homebrew/units.toml and noko-release-units Implementation Plan

**Plan ID**: `p0-16-noko-release-units`
**Status**: Ready (Wave 2 — IMPL-00B Owner-Authorized)
**Parent Umbrella**: `impl-plans/active/p0-release-supply-chain.md`
**Depends On**: `p0-08-workspace-deps-scaffolds`
**Design Reference**: `design-docs/specs/architecture.md` (§§3.8, 6, 7.1); `design-docs/specs/command.md` (§5); `design-docs/specs/dependencies.md` (§3); `design-docs/specs/decisions.md` (`D12`, `D14`, `D16`, `D20`)

---

## 1. Intent, Context, and Ownership

Implement the exact `IMPL-00B` release tooling slice defined in `design-docs/specs/architecture.md` §3.8 and §7.1 (`IMPL-00B-DESIGN-01`):
1. **Task 1 (`packaging/homebrew/units.toml` + `crates/tooling/noko-release-units`)**: Author the Wave 1 baseline Homebrew manifest matching `design-docs/specs/command.md` Section 5 (**24 units, 55 binaries, 54 formulas, 1 macOS cask `noko-app`**), the manifest loader/validator (`manifest.rs`, `validate.rs`) enforcing all four `W1-DESIGN-11` relational catalog checks, and the Homebrew formula/cask renderer (`render.rs`).
2. **Task 2 pure triage slice (`crates/tooling/noko-release-units/src/triage.rs` + unit/selftest tests)**: Implement the pure vulnerability triage evaluator (parsing the `Active Vulnerability Triage Table` in `design-docs/specs/dependencies.md` and `cargo audit --json`, enforcing exact `^RUSTSEC-[0-9]{4}-[0-9]{4,}$` IDs, `Review Date >= current UTC date`, non-empty reasons, active `upgrade`/`replace` failure, and production override-env rejection over caller-injected environment slices with zero ambient `std::env` calls).

`Cargo.toml` (`[lints] workspace = true`, `unsafe_code = "forbid"`) and `Cargo.lock` are pre-scaffolded and frozen by Wave 1 (`p0-08-workspace-deps-scaffolds`). This worker touches ONLY `packaging/homebrew/units.toml`, `crates/tooling/noko-release-units/{src,tests}`, and its own Progress Log.

### Write Ownership

- **writePaths**: `packaging/homebrew/units.toml`, `crates/tooling/noko-release-units/src`, `crates/tooling/noko-release-units/tests`, `impl-plans/active/p0-16-noko-release-units.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT touch `Cargo.toml`, `Cargo.lock`, `mise.toml`, `AGENTS.md`, `formal/NokoSpec/`, or any other crate.
- Do NOT create `deny.toml`, `scripts/build-homebrew-release.sh`, `scripts/render-homebrew-formula.sh`, `scripts/audit-gate.sh`, `crates/tooling/noko-formal-harness`, or `crates/tooling/noko-testgate` (those deferred infrastructure items retain their existing owners outside `IMPL-00B`).
- Do NOT add the Wave 3 `W3-AMEND-01`/`W8-REC-01` +4 OCR/YouTube tier binaries here (Phase 0B enforces the `command.md` §5 Wave 1 baseline: 24 units, 55 binaries, 54 formulas, 1 cask; Phase 3/9 owns that reconciliation).
- NEVER include `"gateway"` (case-insensitive) anywhere in `packaging/homebrew/units.toml` (`D12`, checked live by `noko-archtest` `GatewayBan`!).
- NEVER call `std::env::{var, var_os, vars, vars_os, set_var}` in `crates/tooling/noko-release-units/src/` (`noko-archtest` `EnvIsolation` scans all `crates/**/src/**/*.rs`!). `triage.rs` MUST take injected `&[(String, String)]` environment slices.
- Do NOT use `unsafe` (`unsafe_code = "forbid"`).

---

## 2. Repository Patterns to Follow

- Authoritative 24-unit / 55-binary / 54-formula / 1-cask inventory: `design-docs/specs/command.md:371-409`.
- Live `GatewayBan` TOML description check: `crates/tooling/noko-archtest/src/scan.rs:217-229,427-437`.
- Vulnerability triage policy & table format: `design-docs/specs/dependencies.md:73-99`.
- Coding standards: `.claude/skills/rust-coding-standards/SKILL.md` (every `.rs` file strictly `< 1000` lines).

---

## 3. Deliverables and Module Specifications

### 3.1 `packaging/homebrew/units.toml`

Exact Wave 1 baseline from `design-docs/specs/command.md` §5 (**24 units, 55 binaries, 54 formulas, 1 cask**):
- **4 `standalone_only = true` units** (no `plugin_dir`, no workflow `noko-plugin.toml`):
  1. `noko` (formula; bin `noko`; all 4 targets; `version_command = "--version"`)
  2. `noko-app` (`kind = "cask"`; bin `noko-app`; target `["darwin-arm64"]`; `version_command = "--version"`)
  3. `noko-ai-agents` (formula; bin `noko-ai-agents`; all 4 targets)
  4. `noko-apple` (formula; bins `["noko-apple", "noko-apple-reader"]`; target `["darwin-arm64"]` ONLY per `D16`; `libexec = ["NokoAppleNotifier.app"]`; non-empty `tier_forbids` on `noko-apple-reader`)
- **20 dual-mode official plugin units** (`standalone_only = false`, `plugin_dir = "crates/plugins/<name>"`, all 4 targets `["darwin-arm64", "darwin-x64", "linux-arm64", "linux-x64"]`):
  5. `noko-x` (`crates/plugins/x`; bins `noko-x-reader`, `noko-x-writer`; `version_command = "version"`)
  6. `noko-gmail` (`crates/plugins/gmail`; 5 bins: `noko-gmail-reader`, `-sender`, `-draft`, `-threads`, `-message-box`)
  7. `noko-google-service` (`crates/plugins/google-service`; 5 bins: `-reader`, `-writer`, `-admin`, `-deleter`, `-auth`)
  8. `noko-google-analytics` (`crates/plugins/google-analytics`; 3 bins: `-reader`, `-writer`, `-admin`)
  9. `noko-google-documents` (`crates/plugins/google-documents`; 6 bins: `noko-google-docs-{reader,writer}`, `noko-google-sheet-{reader,writer}`, `noko-google-drive-{reader,writer}`)
  10. `noko-google-calendar` (`crates/plugins/google-calendar`; 2 bins: `-reader`, `-writer`)
  11. `noko-google-marketing` (`crates/plugins/google-marketing`; 4 bins: `-reader`, `-writer`, `-deleter`, `-admin`)
  12. `noko-google-document-ocr` (`crates/plugins/google-document-ocr`; 1 bin: `noko-google-document-ocr`)
  13. `noko-notion` (`crates/plugins/notion`; 2 bins: `-reader`, `-writer`)
  14. `noko-youtube` (`crates/plugins/youtube`; 1 bin: `noko-youtube`)
  15. `noko-wrike` (`crates/plugins/wrike`; 3 bins: `-reader`, `-writer`, `-admin`)
  16. `noko-s3` (`crates/plugins/s3`; 1 bin: `noko-s3`)
  17. `noko-web` (`crates/plugins/web`; 1 bin: `noko-web`)
  18. `noko-webhooky` (`crates/plugins/webhooky`; 1 bin: `noko-webhooky`)
  19. `noko-anydoc` (`crates/plugins/anydoc`; 1 bin: `noko-anydoc`)
  20. `noko-resend` (`crates/plugins/resend`; 2 bins: `-reader`, `-writer`)
  21. `noko-thread` (`crates/plugins/thread`; 2 bins: `-reader`, `-writer`)
  22. `noko-instagram` (`crates/plugins/instagram`; 2 bins: `-reader`, `-writer`)
  23. `noko-meta-marketing` (`crates/plugins/meta-marketing`; 4 bins: `-reader`, `-writer`, `-deleter`, `-trusted-head-broker`)
  24. `noko-tiktok-business` (`crates/plugins/tiktok-business`; 2 bins: `-reader`, `-writer`)
- Every tiered lower-tier binary (`*-reader`, `*-writer`, `*-draft`, `*-threads`, `*-message-box`, etc. where higher tiers exist in the family) carries non-empty `tier_forbids` naming the forbidden higher-tier crate names. Every description is D12-clean (zero `"gateway"`).

### 3.2 `crates/tooling/noko-release-units/src/{lib.rs,manifest.rs,validate.rs,render.rs,triage.rs}`

1. **`manifest.rs`**:
   - Typed serde models: `Manifest { units: Vec<Unit> }`, `Unit { name, kind: UnitKind, standalone_only: bool, plugin_dir: Option<String>, binaries: Vec<String>, formulas: Vec<String>, targets: Vec<Target>, tier_forbids: BTreeMap<String, Vec<String>>, version_command: String, description: String, libexec: Vec<String> }`, `UnitKind { Formula, Cask }`, `Target { DarwinArm64, DarwinX64, LinuxArm64, LinuxX64 }` (`kebab-case`), `TierRule`, `PluginManifestRef` (parsing `noko-plugin.toml` `id`, `[[actions]]`, `[[events]]`, `[[startup]]` with `executable` and `workflow_ids`).
   - `load_manifest(path: &Path) -> Result<Manifest, ReleaseError>` and `parse_manifest(toml_str: &str) -> Result<Manifest, ReleaseError>`.
2. **`validate.rs`**:
   - `validate_manifest(m: &Manifest) -> Result<(), Vec<ValidationError>>` (run live on `packaging/homebrew/units.toml`!):
     - Exact Wave 1 counts: `24` units, `55` binaries, `54` formulas, `1` cask (`noko-app`), `20` dual-mode official plugins + `4` `standalone_only` units (`noko`, `noko-app`, `noko-ai-agents`, `noko-apple`).
     - Zero `"gateway"` (case-insensitive) in any unit name, binary name, formula name, or description (`D12`).
     - Unique unit names, unique binary names, unique formula names; 1:1 non-cask binary-to-formula correspondence and 1:1 `noko-app` cask correspondence.
     - `standalone_only == true` strictly for `{noko, noko-app, noko-ai-agents, noko-apple}` (and no `plugin_dir` on standalone-only units; required `plugin_dir = "crates/plugins/<...>"` on the 20 dual-mode plugins).
     - `noko-apple` restricted strictly to `[Target::DarwinArm64]` with `NokoAppleNotifier.app` in `libexec` (`D16`); `noko-app` cask restricted to `[Target::DarwinArm64]`.
     - Non-empty `tier_forbids` for every lower-tier binary (e.g., `*-reader`, and `*-writer`/`*-draft` when higher tiers exist in the unit).
     - `version_command` is `"version"` for `noko-x` and `"--version"` for all other units.
   - `validate_workspace_catalog(m: &Manifest, bins_root: &Path, plugins_root: &Path) -> Result<(), Vec<ValidationError>>` (all four `W1-DESIGN-11` relational checks, exercised thoroughly against synthetic temp workspaces during Phase 0B while live `bins/` and `crates/plugins/` do not yet exist):
     1. 1-to-many archive-to-binary partition: every binary crate dir in `bins_root` belongs to exactly one unit and every declared binary exists under `bins_root`.
     2. 1:1 formula/cask correspondence & manifest invariants (delegating to `validate_manifest`).
     3. All 20 official plugins under `plugins_root` have a valid `noko-plugin.toml` whose every `[[actions]]`, `[[events]]`, and `[[startup]]` `executable` resolves to a shipped binary declared in `m` AND present in `bins_root`; reject dangling executables and duplicate `workflow_ids` across official plugins.
     4. Standalone-only allowance (`D16`): `standalone_only` units require no `noko-plugin.toml`, and `plugins_root/apple/noko-plugin.toml` (or any Apple workflow binding) is explicitly rejected.
3. **`render.rs`**:
   - `render_formula(m: &Manifest, formula: &str, version: &str, base_url: &str, checksums: &BTreeMap<Target, String>) -> Result<String, ReleaseError>`: emits valid Homebrew Ruby `Formula` class with D12-clean `desc`, `on_macos`/`on_linux` arch blocks (or macOS-only `on_macos` + `libexec.install "NokoAppleNotifier.app"` for `noko-apple`), `bin.install "<binary>"`, and `test do` invoking `bin/"<binary>", "<version_command>"` (`version` for `noko-x-*`, `--version` otherwise).
   - `render_cask(m: &Manifest, version: &str, sha256: &str) -> Result<String, ReleaseError>`: emits valid Homebrew `cask "noko-app"` with `arch arm:`, `app "Noko.app"`, D12-clean `desc`.
4. **`triage.rs`** (Task 2 pure evaluator contract & selftestable logic — ZERO `std::env` calls!):
   - Constant `pub const FORBIDDEN_OVERRIDE_ENV_VARS: [&str; 3] = ["NOKO_AUDIT_INPUT", "NOKO_AUDIT_NOW", "NOKO_AUDIT_TRIAGE_FILE"];`.
   - `pub fn reject_forbidden_override_env(env: &[(String, String)]) -> Result<(), TriageError>`: if any key in `FORBIDDEN_OVERRIDE_ENV_VARS` is present (even empty), returns `Err(TriageError::ForbiddenOverrideEnv(name))` whose `Display` formats exact diagnostic `audit: forbidden override environment variable set: <NAME>`.
   - `pub fn parse_triage_table(markdown: &str) -> Result<Vec<TriageRow>, TriageError>`: parses the `### 3.3 Active Vulnerability Triage Table` markdown table from `dependencies.md` (ignoring the placeholder `(none recorded yet; ...)` row).
   - `pub fn evaluate_audit(audit_json: &str, triage_rows: &[TriageRow], today_utc: chrono::NaiveDate, env: &[(String, String)], production_mode: bool) -> Result<TriageReport, TriageError>`:
     - When `production_mode == true`, first enforces `reject_forbidden_override_env(env)?`.
     - Parses `cargo audit --json` vulnerabilities (failing on malformed JSON or scanner error).
     - Validates every `TriageRow`: exact `^RUSTSEC-[0-9]{4}-[0-9]{4,}$` ID (rejects wildcards like `RUSTSEC-2026-*`), non-empty trimmed reason, valid `YYYY-MM-DD` review date; rejects active `upgrade` or `replace` rows; rejects expired `accept` rows (`review_date < today_utc`).
     - Fails on any unmatched reachable advisory; passes when every active advisory is matched by a valid non-expired `accept` row (or zero active advisories exist).

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - Live `noko-archtest` runs `GatewayBan` on `packaging/homebrew/units.toml` as soon as the file exists — double-check zero `"gateway"` substrings anywhere in `units.toml`!
  - Live `noko-archtest` runs `EnvIsolation` on `crates/tooling/noko-release-units/src/**/*.rs` — NEVER call `std::env::var*` inside `src/`.
  - Double-check binary count arithmetic across all 24 units: `1+1+1 + 2+5+5+3+6+2+4+1+2+1+3+2+1+1+1+1+2+2+2+4+2 = 55` binaries (`54` formulas + `1` cask).
  - Verify `parse_triage_table` parses the live `design-docs/specs/dependencies.md` placeholder table cleanly as 0 active rows.
- **Test cases (input -> expected)**:
  - Live `packaging/homebrew/units.toml` via `load_manifest` + `validate_manifest` -> `Ok(())` with exact counts `24` units, `55` binaries, `54` formulas, `1` cask (`noko-app`).
  - Mutated manifests: `"gateway"` in any description -> rejected; missing `tier_forbids` on `noko-gmail-reader` -> rejected; `linux-x64` added to `noko-apple` -> rejected; wrong unit/binary count -> rejected.
  - Synthetic `validate_workspace_catalog`: valid 55-bin + 20-plugin temp workspace -> `Ok(())`; dangling `noko-plugin.toml` action executable -> rejected; duplicate `workflow_ids` across two official plugins -> rejected; `plugins/apple/noko-plugin.toml` present -> rejected; extra unmapped dir in `bins/` -> rejected.
  - Formula & cask rendering snapshots: `noko-gmail-reader` renders `on_macos` + `on_linux` + `--version` test; `noko-x-reader` renders `version` subcommand test; `noko-webhooky` and `noko-anydoc` render all 4 targets; `noko-apple` renders macOS-only block with `NokoAppleNotifier.app` in `libexec`; `noko-app` renders valid cask. Zero `"gateway"` in any rendered output.
  - Triage selftest suite (`triage.rs`):
    - `production_mode = true` with each of `NOKO_AUDIT_INPUT`, `NOKO_AUDIT_NOW`, `NOKO_AUDIT_TRIAGE_FILE` set -> fails with exact `audit: forbidden override environment variable set: <NAME>`.
    - Unmatched `RUSTSEC-2026-0001` -> fails.
    - Valid non-expired `accept` row (`review_date >= today_utc`, exact ID, non-empty reason) -> passes.
    - Expired `accept` row (`review_date < today_utc`) -> fails.
    - Wildcard `RUSTSEC-2026-*` -> fails.
    - Active `upgrade` or `replace` row -> fails.
    - Malformed `cargo audit --json` -> fails.
    - Live `design-docs/specs/dependencies.md` table + empty audit JSON -> passes cleanly.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-release-units --lib --locked` -> library compiles cleanly without `[dev-dependencies]` unification.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-release-units -- --check` -> formatting clean.
- `CARGO_TERM_QUIET=true cargo clippy -p noko-release-units --all-targets --locked -- -D warnings` -> zero warnings.
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-release-units --locked` -> all manifest, 4-check synthetic catalog, rendering, and pure triage selftest tests pass.

### Completion Criteria

- [x] `packaging/homebrew/units.toml` exists with exact Wave 1 baseline (24 units, 55 binaries, 54 formulas, 1 cask, zero `"gateway"`, D16/D20 compliant)
- [x] `noko-release-units` (`lib`, `manifest`, `validate`, `render`, `triage`) implemented with `unsafe_code = "forbid"` and zero `std::env` in `src/`
- [x] All live manifest, synthetic 4-check catalog, rendering, and Task 2 pure triage selftest tests pass
- [x] Deferred Tasks 2–4 external infrastructure (`deny.toml`, `scripts/*.sh`, `noko-formal-harness`, `noko-testgate`) NOT created here
- [x] Every file strictly `< 1000` lines; check `--lib`, fmt, clippy `-D warnings`, and nextest `--locked` exit `0`; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-28 (Step 4 Plan Creation)
- Plan authored against accepted `architecture.md` §§3.8, 7.1 (`IMPL-00B-DESIGN-01`), `command.md` §5, `dependencies.md` §3, and `p0-release-supply-chain.md`.
- Pending Wave 2 execution after `p0-08-workspace-deps-scaffolds`.

### Session: 2026-11-28 (Step 6 Implementation)
- Implemented the Wave 1 catalog, manifest and workspace validation, Homebrew rendering, and pure triage evaluator with injected environment.
- Scoped check, fmt, clippy, and nextest passed; nextest ran 4 tests with 0 failures. Logs and edit intentions are in `tmp/impl-00b-p0-foundation-part-b/p0-16-noko-release-units/`.
- Formal integrity, adversarial, and integration review remain downstream; deferred release infrastructure remains outside this plan.

### Session: 2026-11-28 (Test Integrity Revision)
- Addressed P0-16-TRIAGE-01: valid accepted advisories match for either reachability value; invalid reachability still fails validation. Added direct and populated-table regression assertions.
- The focused regression reproduced the prior failure; refreshed scoped check, fmt, clippy, and nextest all passed (4 tests, 0 failures). Revision logs are in `tmp/impl-00b-p0-foundation-part-b/p0-16-noko-release-units/`.
- Independent integrity and adversarial re-review remains downstream.
