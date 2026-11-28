# P0 Release and Supply-Chain Tooling Implementation Plan

**Plan ID**: `p0-release-supply-chain`
**Status**: Ready (IMPL-00B Scoped Slice Owner-Authorized — Delegated to Child Plans `p0-08`, `p0-16`; External Tasks 2–4 Infrastructure Deferred)
**Design Reference**: `design-docs/specs/architecture.md#38-layer-7-release-verification-and-conformance-tooling`, `#6-distribution-and-packaging`, `#71-binding-global-d17--d21-production-start-gate`; `design-docs/specs/command.md#5-standalone-tool-binaries-official-plugins-and-homebrew-units`; `design-docs/specs/dependencies.md#3-supply-chain-security-and-vulnerability-triage-policy`; `design-docs/specs/design-lean-verification.md#62-differential-testing-flow`; `design-docs/specs/decisions.md` (`D12`, `D14`, `D16`, `D17`, `D20`, `D21`)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## 1. Intent, Context, and Scoped IMPL-00B Authorization

This umbrella plan specifies the Phase 0 release packaging manifest (`packaging/homebrew/units.toml`), Homebrew release/formula scripts, workspace release-unit and `noko-plugin.toml` manifest validator (`noko-release-units`), supply-chain audit configuration (`deny.toml` + triage evaluator), and verification harness skeletons (`noko-formal-harness`, `noko-testgate`).

**Scoped Owner Authorization (`IMPL-00B`)**: Per `design-docs/specs/architecture.md` §3.8 and §7.1, the project owner's scoped `IMPL-00B` authorization **supersedes the Wave 1 Global D17/D21 gate wording** for the enumerated `IMPL-00B` release slice: **Task 1 (`packaging/homebrew/units.toml` + `crates/tooling/noko-release-units`) plus Task 2's pure vulnerability triage evaluator contract and unit/selftest tests inside `crates/tooling/noko-release-units/src/triage.rs`** (delegated to child plans `p0-08-workspace-deps-scaffolds` and `p0-16-noko-release-units`). External infrastructure outside `noko-release-units` (`deny.toml`, `scripts/build-homebrew-release.sh`, `scripts/render-homebrew-formula.sh`, `scripts/audit-gate.sh`, `crates/tooling/noko-formal-harness`, `crates/tooling/noko-testgate`), `GATE-0`/`W8-REC-06`, and the Phase 3/9 `W3-AMEND-01`/`W8-REC-01` +4-binary catalog expansion retain their existing ownership outside `IMPL-00B`.

### Scope

- **Included**: `packaging/homebrew/units.toml`, `crates/tooling/noko-release-units`, `crates/tooling/noko-formal-harness`, `crates/tooling/noko-testgate`, `deny.toml`, `scripts/build-homebrew-release.sh`, `scripts/render-homebrew-formula.sh`, and `scripts/audit-gate.sh` (or Rust binary inside `noko-release-units`).
- **Excluded**: End-user binaries under `bins/*` (owned by Phases 2, 3, 7, 8); macOS signing/notarization execution; pushing to Homebrew taps (`gitPush: false` and Git Email Privacy Gate).

### Non-Goals and Pitfalls to Avoid

- NEVER include the word `"gateway"` (case-insensitive) in any Homebrew unit name, formula name, formula description, or cask description (`D12`).
- NEVER include any legacy standalone worker binary, deprecated alias binaries (`google-documents`, `google-marketing` reader alias), or register `noko-apple` as a built-in workflow plugin (`D14`, `D16`, `D20`).
- NEVER enforce a false four-way bijection across `units.toml`, `bins/*`, `crates/plugins/*`, and `command.md`; archive units are 1-to-many with binaries (`noko-gmail` -> 5 binaries) and four units are standalone-only without workflow `noko-plugin.toml` manifests (`W1-DESIGN-11`).
- NEVER allow test/fixture override env vars (`NOKO_AUDIT_INPUT`, `NOKO_AUDIT_NOW`, `NOKO_AUDIT_TRIAGE_FILE`) in production `mise run audit`; reject them explicitly on stderr and isolate fixture tests in `mise run audit:selftest`.
- NEVER link `crates/tooling/*` into any installed binary under `bins/*`.

---

## 2. Deliverables and Module Specifications

### Task 1: `packaging/homebrew/units.toml` and `crates/tooling/noko-release-units`

- **Files**: `packaging/homebrew/units.toml`, `crates/tooling/noko-release-units/Cargo.toml`, `crates/tooling/noko-release-units/src/{lib.rs,manifest.rs,validate.rs,render.rs,triage.rs}`
- **Lint Boundary**: Inherits `[lints] workspace = true` (`unsafe_code = "forbid"`).
- **Manifest Contract (`units.toml`)**:
  - Declares all **24 units**, **55 binaries**, **54 Homebrew formulas**, and **1 macOS cask (`noko-app`)** exactly matching `design-docs/specs/command.md` Section 5 (covering the 20 dual-mode official plugin families including `noko-webhooky` and `noko-anydoc`, plus standalone-only `noko`, `noko-app`, `noko-ai-agents`, and macOS-only `noko-apple`).
  - Per-unit fields: `name`, `kind` (`formula | cask`), `standalone_only` (`bool`, `true` strictly for `noko`, `noko-app`, `noko-ai-agents`, and `noko-apple`), `plugin_dir` (optional `crates/plugins/<name>` for the 20 dual-mode official plugins), `binaries`, `formulas`, `targets` (`darwin-arm64`, `darwin-x64`, `linux-arm64`, `linux-x64`; `darwin-arm64` only for `noko-apple` and `noko-app` cask), `tier_forbids` (forbidden higher-tier crate names per binary for `noko-archtest`), `version_command` (`--version` or `version` for `noko-x-*`), `description` (D12-clean), optional `libexec` (`NokoAppleNotifier.app` for `noko-apple`).
- **Public API (`noko-release-units`)**:
  - Structs `Manifest`, `Unit`, `Target`, `UnitKind`, `TierRule`, `PluginManifestRef`.
  - Functions: `load_manifest(path: &Path) -> Result<Manifest, ReleaseError>`, `validate_manifest(m: &Manifest) -> Result<(), Vec<ValidationError>>`, `validate_workspace_catalog(m: &Manifest, bins_root: &Path, plugins_root: &Path) -> Result<(), Vec<ValidationError>>`, `render_formula(m: &Manifest, formula: &str, version: &str, base_url: &str, checksums: &BTreeMap<Target, String>) -> Result<String, ReleaseError>`, `render_cask(m: &Manifest, version: &str, sha256: &str) -> Result<String, ReleaseError>`.
  - **Four Explicit Relational Catalog Checks (`W1-DESIGN-11`)**:
    1. **1-to-many archive-to-binary partition**: Every binary crate in `bins/*` belongs to exactly one archive unit in `units.toml` and every declared binary exists in `bins/*` (accepting multi-binary tiered units such as `noko-gmail` with 5 binaries and `noko-google-documents` with 6 binaries; total 24 units -> 55 binaries; staged incrementally until Phase 9 full population).
    2. **1:1 formula/cask correspondence**: Every non-cask binary maps 1:1 to a unique Homebrew formula (54 formulas), and `noko-app` maps 1:1 to the single macOS cask (1 cask); zero `"gateway"` strings in any unit, formula, or description (`D12`); non-empty `tier_forbids` on all tiered binaries; `noko-apple` restricted to `darwin-arm64`.
    3. **Official plugin manifest action resolution (`D20`)**: Every one of the 20 official workflow plugin packages under `crates/plugins/*` carries a valid `noko-plugin.toml` whose every `[[actions]]`, `[[events]]`, and `[[startup]]` executable resolves to a shipped binary declared in `units.toml` and `bins/*` (rejecting dangling executable references, duplicate `workflow_ids` across official plugins, or Apple workflow bindings).
    4. **Standalone-only unit allowance (`D16`)**: `noko`, `noko-app`, `noko-ai-agents`, and macOS-only `noko-apple` are flagged `standalone_only = true`, require no workflow `noko-plugin.toml`, and `noko-apple` fails validation if a workflow `noko-plugin.toml` is present.

### Task 2: Supply-Chain Audit (`deny.toml` and Vulnerability Triage Evaluator)

- **Files**: `deny.toml`, `crates/tooling/noko-release-units/src/triage.rs`, `scripts/audit-gate.sh`
- **Contract**:
  - `deny.toml`: Configures `advisories`, approved OSI license allowlist (`MIT`, `Apache-2.0`, `BSD-2-Clause`, `BSD-3-Clause`, `ISC`, `MPL-2.0`, `Unicode-3.0`, `Zlib`), banned crates, and restricted registry/git sources.
  - Triage evaluator parses the `Active Vulnerability Triage Table` in `design-docs/specs/dependencies.md` and `cargo audit --json` output:
    - Rejects any inherited fixture override env var (`NOKO_AUDIT_INPUT`, `NOKO_AUDIT_NOW`, `NOKO_AUDIT_TRIAGE_FILE`) in production mode with diagnostic `audit: forbidden override environment variable set: <NAME>`.
    - Validates every `accept` row has exact `^RUSTSEC-[0-9]{4}-[0-9]{4,}$` ID (no wildcards), non-empty reason, and `Review Date >= current UTC date`.
    - Fails on any unmatched reachable advisory, expired/malformed `accept` row, active `upgrade`/`replace` row, or scanner JSON error.
  - Self-test mode (`audit:selftest`) exercises expired/wildcard/unmatched/accepted fixtures and all-3-override-var rejection without invoking network downloads.

### Task 3: Release Build and Formula Rendering Scripts

- **Files**: `scripts/build-homebrew-release.sh`, `scripts/render-homebrew-formula.sh`
- **Contract**:
  - `build-homebrew-release.sh <unit|all> [target ...]`: Reads `VERSION`, invokes `cargo build --release --locked --target <triple>` for each binary in the unit, packages `dist/homebrew/<unit>-<version>-<target>.tar.gz` + `.sha256` checksums, and verifies `mise run formal:verify` and `mise run audit` passed.
  - `render-homebrew-formula.sh <formula> <version> [output]`: Invokes `noko-release-units` CLI renderer to emit a valid Homebrew Ruby formula with `on_macos` / `on_linux` blocks and a `test do` version smoke check.

### Task 4: Verification Harness Skeletons (`noko-formal-harness`, `noko-testgate`)

- **Files**: `crates/tooling/noko-formal-harness/{Cargo.toml,src/lib.rs}`, `crates/tooling/noko-testgate/{Cargo.toml,src/lib.rs}`
- **Lint Boundary**: Both inherit `[lints] workspace = true` (`unsafe_code = "forbid"`).
- **Public API**:
  - `noko-formal-harness`:
    - `OracleRequest { module: String, func: String, args: Vec<serde_json::Value> }` & `OracleResponse { ok: bool, result: serde_json::Value }` JSONL protocol client spawning `formal/Oracle` when `NOKO_FORMAL_ORACLE=1`.
    - Committed vector loader (`testdata/formal/<module>.jsonl`), staleness manifest SHA-256 checker (hashing Lean model sources & generators, excluding proof-only sections/files), and `StoreDiffHarness` trait for Phase 4 relational `rusqlite` vs `Common.Rel` comparison.
  - `noko-testgate`:
    - Typed live-test gate registry (`LiveGate::Unit`, `LiveGate::Integration`, `LiveGate::External(domain)` mapping to `NOKO_TEST_LIVE_*`) so live network tests skip cleanly by default and never read undocumented env vars.
    - Fixture SHA-256 checksum verifier for committed test fixtures under `testdata/`.

---

## 3. Invariants and Required Test Cases

- **`units.toml` & relational catalog validation tests**:
  - Valid manifest -> exact counts: 24 units, 55 binaries, 54 formulas, 1 cask (`noko-app`), accepting multi-binary `noko-gmail` (5 binaries) and standalone-only `noko-apple` without a workflow `noko-plugin.toml`.
  - Mutated fixture containing `"gateway"` in any description -> rejected by `validate_manifest`.
  - Mutated fixture omitting `tier_forbids` on `noko-gmail-reader`, adding `linux-x64` to `noko-apple`, referencing a dangling `noko-plugin.toml` action executable not in `units.toml`/`bins/*`, duplicating a `workflow_ids` binding across two official plugins, or adding a workflow `noko-plugin.toml` to `noko-apple` -> each rejected.
  - Formula rendering snapshot test: `noko-gmail-reader` renders `on_macos` + `on_linux` blocks and `--version` test; `noko-x-reader` renders `version` subcommand test; `noko-webhooky` and `noko-anydoc` render all-4-target formulas; `noko-apple` renders macOS-only block with `NokoAppleNotifier.app` in `libexec`.
- **Supply-chain triage tests (`audit:selftest`)**:
  - Production mode with any of `NOKO_AUDIT_INPUT`, `NOKO_AUDIT_NOW`, `NOKO_AUDIT_TRIAGE_FILE` set -> non-zero exit with exact forbidden-override diagnostic.
  - Unmatched reachable `RUSTSEC-2026-0001` -> fails; valid non-expired `accept` row -> passes; expired `accept` row (`Review Date < now`) -> fails; wildcard `RUSTSEC-2026-*` -> fails; `upgrade` row with active finding -> fails.
- **`noko-formal-harness` & `noko-testgate` tests**:
  - JSONL round-trip framing and malformed line error handling.
  - Staleness hash mismatch detection when a model file changes without manifest update.
  - `LiveGate` returns disabled when env var unset or `"0"`, enabled only when `"1"`.

---

## 4. Module Status and Dependencies

| Task / Module | Target Path | Depends On | Status |
|---------------|-------------|------------|--------|
| `units.toml` & `noko-release-units` | `packaging/homebrew/units.toml`, `crates/tooling/noko-release-units/` | `p0-foundation-workspace` | NOT_STARTED |
| `deny.toml` & triage evaluator | `deny.toml`, `crates/tooling/noko-release-units/src/triage.rs`, `scripts/audit-gate.sh` | Task 1 | NOT_STARTED |
| Release scripts | `scripts/build-homebrew-release.sh`, `scripts/render-homebrew-formula.sh` | Task 1 | NOT_STARTED |
| `noko-formal-harness` & `noko-testgate` | `crates/tooling/noko-formal-harness/`, `crates/tooling/noko-testgate/` | `p0-foundation-workspace` | NOT_STARTED |

---

## 5. Verification Commands and Completion Criteria

Executed only after the global D17 gate is satisfied:

- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-release-units -p noko-formal-harness -p noko-testgate` -> all manifest, rendering, triage, oracle-codec, and gate tests pass.
- `CARGO_TERM_QUIET=true cargo clippy -p noko-release-units -p noko-formal-harness -p noko-testgate --all-targets -- -D warnings` -> exits `0`.
- `bash -n scripts/build-homebrew-release.sh scripts/render-homebrew-formula.sh scripts/audit-gate.sh` -> exits `0`.
- `cargo deny check` and `cargo audit` (with `audit:selftest`) -> exits `0`.

### Completion Criteria

- [ ] Global D17 & D21 cross-domain gate satisfied before execution
- [ ] `packaging/homebrew/units.toml` validates cleanly (24 units, 55 binaries, 54 formulas, 1 cask, zero `"gateway"` strings) and `noko-release-units` enforces all four relational catalog rules including `noko-plugin.toml` executable resolution and `standalone_only` handling
- [ ] `deny.toml` and triage evaluator enforce exact RustSec ID, non-expired `accept`, and production override rejection
- [ ] `noko-formal-harness` and `noko-testgate` pass unit tests and never link into any end-user binary

---

## 6. Progress Log

### Session: 2026-11-28 (Wave 1 Planning - D20/D21 & W1-DESIGN-11 Sync)
**Tasks Completed**: Plan synchronized with accepted `architecture.md`, `command.md`, `dependencies.md`, `design-lean-verification.md`, and `decisions.md` (`D1`-`D21`): reconciled counts to 24 units / 55 binaries / 54 formulas / 1 cask, replaced four-way bijection with the four relational catalog checks (`W1-DESIGN-11`), added `noko-plugin.toml` executable & `workflow_ids` validation, and aligned global D17/D21 gate.
**Blockers**: Execution gated by Global D17 & D21 Prerequisite.

## Related Plans

- **Depends On**: `p0-foundation-workspace.md`, Global D17 gate
- **Next**: Phase 1 SDK & Auth plans
