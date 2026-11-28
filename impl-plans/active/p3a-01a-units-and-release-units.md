# IMPL-03A Wave 1A: Release Catalog W3-AMEND-01 & Manifest-Binding Validation

**Plan ID**: `p3a-01a-units-and-release-units`
**Status**: In Progress
**Depends On**: None
**Design Reference**: `design-docs/specs/architecture.md` (§§3.4, 3.8, 6, 7.1); `design-docs/specs/command.md` (§5); `design-docs/specs/design-plugins-google-productivity.md` (§§1.4, 3.3, 3.4, 3.7, 4.3, 8.7); `design-docs/specs/decisions.md` (`D12`, `D14`, `D19`, `D20`)

---

## 1. Intent, Context, and Ownership

Reconcile `packaging/homebrew/units.toml` and `crates/tooling/noko-release-units` for owner-authorized `W3-AMEND-01` (24 units, 59 binaries, 58 Homebrew formulas, 1 macOS cask `noko-app`), fix existing crate-name/tier-forbid drift in `units.toml`, and add both incremental live catalog validation (`validate_present_workspace_catalog`) and the required focused `W3-AMEND-01` OCR/YouTube manifest-binding validator that rejects substituting an existing shipped full binary for any restricted action.

### Write Ownership

- **writePaths**: `packaging/homebrew/units.toml`, `crates/tooling/noko-release-units/src`, `crates/tooling/noko-release-units/tests`, `impl-plans/active/p3a-01a-units-and-release-units.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT modify `Cargo.toml`, `Cargo.lock`, `crates/tooling/noko-release-units/Cargo.toml`, `crates/tooling/noko-archtest/*`, `AGENTS.md`, `CLAUDE.md`, `mise.toml`, or `formal/NokoSpec/`.
- Do NOT break existing `validate_workspace_catalog` full 24-unit synthetic validation semantics or require absent later-phase units (`x`, `s3`, `web`, etc.) in `validate_present_workspace_catalog`.
- Do NOT emit `"gateway"` (case-insensitive) in any unit name, binary name, formula name, or `description` (`D12`).
- Do NOT call `std::env::var*` in `crates/tooling/noko-release-units/src/` (`EnvIsolation`).

---

## 2. Repository Patterns to Follow

- Manifest schema and loader: `crates/tooling/noko-release-units/src/manifest.rs:Manifest`, `Unit`, `PluginManifestRef`, `TierRule`.
- Structural and relational validation style: `crates/tooling/noko-release-units/src/validate.rs:validate_manifest`, `validate_workspace_catalog`.
- Live/synthetic test harness: `crates/tooling/noko-release-units/tests/release.rs:live_and_mutated_catalog`, `workspace_relational_checks`.

---

## 3. Deliverables and Contracts

### 3.1 `packaging/homebrew/units.toml` Updates

1. **`noko-google-documents`** (lines 91–102): Keep all 6 binaries/formulas; extend `tier_forbids` with disjoint writer rules:
   - `"noko-google-docs-writer" = ["noko-plugin-gdocs-read"]`
   - `"noko-google-sheet-writer" = ["noko-plugin-gdocs-read"]`
   - `"noko-google-drive-writer" = ["noko-plugin-gdocs-read"]`
2. **`noko-google-calendar`** (line 115): Fix `"noko-google-calendar-reader" = ["noko-plugin-gcalendar-write"]` -> `["noko-plugin-gcal-write"]`.
3. **`noko-google-document-ocr`** (lines 130–141):
   - `binaries = ["noko-google-document-ocr-reader", "noko-google-document-ocr-writer", "noko-google-document-ocr-deleter", "noko-google-document-ocr"]`
   - `formulas = ["noko-google-document-ocr-reader", "noko-google-document-ocr-writer", "noko-google-document-ocr-deleter", "noko-google-document-ocr"]`
   - `description = "Tier-isolated Google Document OCR CLI and plugin tools"` (D12-clean)
   - `tier_forbids = { "noko-google-document-ocr-reader" = ["noko-plugin-gocr-write", "noko-plugin-gocr-delete"], "noko-google-document-ocr-writer" = ["noko-plugin-gocr-delete"], "noko-google-document-ocr-deleter" = ["noko-plugin-gocr-write"] }`
4. **`noko-youtube`** (lines 156–167):
   - `binaries = ["noko-youtube-reader", "noko-youtube"]`
   - `formulas = ["noko-youtube-reader", "noko-youtube"]`
   - `description = "Tier-isolated YouTube data and transcript CLI and plugin tools"` (D12-clean)
   - `tier_forbids = { "noko-youtube-reader" = ["noko-plugin-youtube-write"] }`

### 3.2 `crates/tooling/noko-release-units/src/` Updates

1. **`validate_manifest(m: &Manifest) -> Result<(), Vec<ValidationError>>`** (`src/validate.rs`):
   - Update expected catalog counts from `(24, 55, 54, 1)` to `(24, 59, 58, 1)`.
   - Keep `lower`-tier `tier_forbids` enforcement working for all 59 binaries (including `noko-google-document-ocr-reader`, `noko-google-document-ocr-writer`, and `noko-youtube-reader`).
2. **`validate_present_workspace_catalog(m: &Manifest, bins_root: &Path, plugins_root: &Path) -> Result<(), Vec<ValidationError>>`** (`src/validate.rs`, re-exported if appropriate):
   - Runs `validate_manifest(m)`.
   - If `bins_root` exists, asserts every directory under `bins_root` belongs to a declared binary in `m` (rejecting unmapped binaries; does NOT fail on absent later-phase bins).
   - If `plugins_root` exists:
     - Rejects `plugins_root.join("apple/noko-plugin.toml")` if present.
     - For every present directory `<dir>` under `plugins_root`, verifies `<dir>` matches a non-standalone unit's `plugin_dir = "crates/plugins/<dir>"` in `m`, parses `<dir>/noko-plugin.toml` (`PluginManifestRef`), rejects empty or `"apple"` IDs, rejects any `description` containing `"gateway"`, verifies every `actions`/`events`/`startup` `executable` is declared in `m` AND exists as a directory under `bins_root` (when `bins_root` exists), and asserts global uniqueness of `workflow_ids` across all present manifests.
     - Invokes `validate_w3_amend_01_bindings(plugins_root)` for any present `google-document-ocr` or `youtube` manifest.
3. **`validate_w3_amend_01_bindings(plugins_root: &Path) -> Result<(), Vec<ValidationError>>`** (`src/validate.rs`):
   - Preserve the existing public struct name `TierRule` in `src/manifest.rs` (do NOT rename it), adding `#[serde(default)] pub name: String` to `TierRule` and `#[serde(default)] pub description: Option<String>` to `PluginManifestRef` so existing synthetic manifests that omit `name`/`description` continue deserializing cleanly.
   - When `plugins_root.join("google-document-ocr/noko-plugin.toml")` exists, assert exact required `(action.name, workflow_id) -> executable` bindings matching `design-plugins-google-productivity.md` §1.4 & §8.7:
     - `("read", "noko/google-document-ocr-read")` -> `"noko-google-document-ocr-reader"`
     - `("write", "noko/google-document-ocr-write")` -> `"noko-google-document-ocr-writer"`
     - `("delete", "noko/google-document-ocr-delete")` -> `"noko-google-document-ocr-deleter"`
     - Reject any missing/misnamed required `(action.name, workflow_id)` pair, and reject ANY action in `google-document-ocr/noko-plugin.toml` that binds `executable == "noko-google-document-ocr"` (the full standalone binary MUST NOT be bound by restricted OCR plugin actions).
   - When `plugins_root.join("youtube/noko-plugin.toml")` exists, assert exact required `(action.name, workflow_id) -> executable` bindings matching §1.4 & §8.7:
     - `("read", "noko/youtube-read")` and `("read", "riela/youtube-gateway-read")` -> `"noko-youtube-reader"`
     - `("collect", "noko/youtube-collect")` and `("collect", "riela/youtube-collect")` -> `"noko-youtube-reader"`
     - `("write", "noko/youtube-write")` -> `"noko-youtube"`
     - Reject any missing/misnamed required `(action.name, workflow_id)` pair or any non-`"write"` action binding `"noko-youtube"` (or another binary).

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - Do NOT break existing `tests/release.rs:workspace_relational_checks` synthetic fixtures which write minimal `noko-plugin.toml` files (`id`, `[[actions]]` with `executable`, `workflow_ids` without `name`); keep `TierRule::name` `#[serde(default)]` and keep `validate_workspace_catalog` separate from `validate_w3_amend_01_bindings` (invoke `validate_w3_amend_01_bindings` in `validate_present_workspace_catalog` and dedicated W3-AMEND-01 tests).
  - Keep every `.rs` file strictly `< 1000` lines and `unsafe_code = "forbid"`.
- **Required Test Cases (`crates/tooling/noko-release-units/tests/release.rs`)**:
  - Live `packaging/homebrew/units.toml` -> `validate_manifest` passes with 24 units, 59 binaries, 58 formulas, 1 cask; `render_formula` succeeds for `noko-google-document-ocr-reader`, `noko-google-document-ocr`, `noko-youtube-reader`, `noko-youtube` with D12-clean output.
  - `validate_present_workspace_catalog` on empty/absent `bins/` and `plugins/` -> passes cleanly.
  - `validate_present_workspace_catalog` with valid Phase 3A OCR + YouTube fixture (both full and tier binaries present, exact §1.4 `[[actions]]` with matching `name`, `workflow_ids`, and `executable`) -> passes.
  - **Negative full-binary substitution and wrong/missing action-name fixtures**:
    - YouTube manifest with `name = "read"` or `name = "collect"` (`noko/youtube-read` / `noko/youtube-collect`) pointing to existing `"noko-youtube"` instead of `"noko-youtube-reader"` -> fails validation.
    - OCR manifest with `name = "read"`, `"write"`, or `"delete"` (`noko/google-document-ocr-{read,write,delete}`) pointing to existing `"noko-google-document-ocr"` -> fails validation.
    - OCR or YouTube manifest with correct `executable` and `workflow_ids` but missing or wrong `action.name` (e.g., `name = ""` or `name = "fetch"` instead of `"read"`/`"collect"`) -> fails validation.
  - Live workspace test in `tests/release.rs`: runs `validate_present_workspace_catalog(&manifest(), Path::new("../../../bins"), Path::new("../../../crates/plugins"))` -> passes cleanly now (absent trees) and enforces live manifests/bins once Phase 3A lands!

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-release-units -- --check` -> clean formatting.
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-release-units --all-targets --locked -- -D warnings` -> zero warnings.
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-release-units --locked` -> all manifest, formula, triage, present-catalog, and W3-AMEND-01 positive/negative binding tests pass.

### Completion Criteria

- [x] `packaging/homebrew/units.toml` updated to 24 units / 59 binaries / 58 formulas / 1 cask with `noko-plugin-gcal-write`, Google Docs disjoint writer forbids, and OCR/YouTube tier binaries & forbids.
- [x] `validate_manifest`, `validate_present_workspace_catalog`, and `validate_w3_amend_01_bindings` implemented with positive and negative full-binary substitution tests.
- [x] All 3 verification commands exit `0`; zero `Cargo.toml`/`Cargo.lock` edits; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Planning)
- **Status**: Ready for Wave 1A execution.

### Session: 2026-11-29 (Step 6 Implementation)
- Updated release catalog and incremental workspace and W3-AMEND-01 binding validation, with positive and negative fixtures.
- Offline package format and clippy checks passed; nextest passed 5 tests. No Cargo manifests or lockfile were edited.
- Formal reviews and workflow finalization remain downstream.
