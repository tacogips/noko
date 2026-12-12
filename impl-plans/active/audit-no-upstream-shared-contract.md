# AUDIT-NO-UPSTREAM: Shared Contract for Plans ANU-A to ANU-D

**Status**: Ready
**Design Reference**: design-docs/specs/design-verification-cutover.md, section 5.3 (D-AUDIT-NO-UPSTREAM)
**Decision Record**: impl-plans/records/p7-decisions.md, D-AUDIT-NO-UPSTREAM
**Created**: 2026-12-12

All ANU plans must follow this contract. It cannot be dispatched as a plan. Workers read it and never edit it.

## Intent

The owner deleted the `vemna` checkout on purpose ("Noko does not need this; it is enough that Riela's features are ported to Noko and improved."). `noko-audit` and `noko-parity` must stop reading pinned upstream source trees. They must keep every check that does not need upstream source. The upstream-derived required IDs are frozen once into `testdata/audit/frozen-inventory.toml`.

## Pinned library API (owned by ANU-A, consumed by ANU-B and ANU-C)

New module `crates/tooling/noko-audit/src/frozen.rs`, re-exported from `lib.rs`:

```rust
#[derive(Clone, Debug, serde::Deserialize)] #[serde(deny_unknown_fields)]
pub struct FrozenInventory { pub schema: u32, pub decision: String, pub frozen_at: String,
  pub riela_revision: String, pub vemna_revision: String, pub ids: Vec<String>, pub addons: Vec<String>,
  pub surface_cli: Vec<String> }
pub const FROZEN_INVENTORY_FILE: &str = "frozen-inventory.toml";
pub fn parse_frozen_inventory(text: &str) -> Result<FrozenInventory, AuditError>;
pub fn load_frozen_inventory(ledgers_dir: &Path) -> Result<FrozenInventory, AuditError>; // reads ledgers_dir/FROZEN_INVENTORY_FILE
```

In `crates/tooling/noko-audit/src/io.rs` (these signatures replace the `PinnedTrees`-based ones):

```rust
pub fn live_noko_ids(noko_root: &Path) -> Result<Vec<String>, AuditError>;          // sorted, unique
pub fn extract_required_ids(noko_root: &Path, frozen: &FrozenInventory) -> Result<Vec<String>, AuditError>;
pub fn extract_required_defect_ids(noko_root: &Path) -> Result<Vec<String>, AuditError>;
pub fn audit(noko_root: &Path, frozen: &FrozenInventory, ledgers: &Ledgers, gates: &GateEvidence) -> Result<AuditReport, AuditError>;
pub fn audit_with_evidence(noko_root: &Path, frozen: &FrozenInventory, ledgers: &Ledgers, gates: &GateEvidence, evidence: &EvidenceInputs) -> Result<AuditReport, AuditError>;
```

Surface-check rule (design DD-11):
- `extract_required_ids` passes exactly `frozen.surface_cli` as `upstream` to `surface_missing`. The documented side is the `cli:` part of `live_noko_ids`, with the existing rename map and `LEGACY_CLI_EXCLUSIONS`. A non-empty result is `AuditError("unmapped upstream CLI commands: [...]")` and names each ID.
- The return value is `frozen.ids ∪ frozen.surface_cli ∪ live_noko_ids`, sorted and unique.
- `live_noko_ids` uses `cli::documented_commands` unchanged, including its existing `workflow definition <action>` expansion from the row's `Actions:` span.
- `surface_cli` is the independent baseline surface: every `cli:` ledger row ID at ea2b038. It includes the twelve `cli:workflow definition <action>` IDs, so removing one from command.md fails with a named error.
- Never add `LEGACY_CLI_EXCLUSIONS` entries or a warning mode.

`lib.rs` re-exports `FrozenInventory`, `FROZEN_INVENTORY_FILE`, `parse_frozen_inventory`, `load_frozen_inventory`, `live_noko_ids`, `extract_required_ids`, `extract_required_defect_ids`, `audit`, `audit_with_evidence`, `AuditError`, `AuditReport`, `GateEvidence` and `Ledgers`. `PinnedTrees` and `TreePin` no longer exist.

Loader rules (fail closed, each a distinct `AuditError` message):
- missing file
- TOML parse error
- unknown field
- `schema != 1`
- `decision != "D-AUDIT-NO-UPSTREAM"`
- `frozen_at`, `riela_revision` or `vemna_revision` not exactly 40 lowercase hex characters
- empty `ids` or empty `surface_cli`
- duplicate or unsorted entries in `ids`, `addons` or `surface_cli`
- a `surface_cli` entry that does not start with `cli:`

## Frozen file format (created by ANU-B)

```toml
schema = 1
decision = "D-AUDIT-NO-UPSTREAM"
frozen_at = "ea2b03859149a0cd46abc4326803418ca1968ba8"
riela_revision = "53f3a229bb03d7950df28ec8749c1f98c2635b47"
vemna_revision = "515c89c129a340a0c0ff8cebf3b03c4577e4d6e8"
ids = [ ... ]      # sorted, unique, one per line
addons = [ ... ]   # sorted, unique, without the "addon:" prefix
surface_cli = [ ... ]  # sorted, unique; every cli: ledger row ID at ea2b038 (DD-11)
```

## CLI contract (owned by ANU-A; ANU-D updates the callers)

- `noko-audit check --ledgers <dir> --nextest-list <json> --matrix <file> --root <dir> --head <rev> --decisions <file> [--report <out.json>]`
- `noko-audit skeleton --ledgers <dir> --prefix <p>`
- `--trees`, `--vemna-root` and `--search-path` are removed and rejected as unknown flags. The noko root is `.`, resolved in the binary only. Library code reads no `std::env`.
- The exact `audit-check` gate string, identical in `mise-tasks/p10/cutover` and `testdata/audit/matrix.toml`:
  `env HOME="$task_home" NOKO_STATE_DIR="$task_home/state" "$bin" check --ledgers testdata/audit --nextest-list "$out/nextest-list.json" --matrix testdata/audit/matrix.toml --root "$out" --head "$rev" --decisions target/IMPL-07/p7-decisions.md`

## Worker rules

- All plans in a wave run at the same time in this one directory and branch. Edit only your plan's `writePaths` and your own plan file's Progress Log.
- Read each file immediately before editing it. Record its `shasum -a 256` before and after, plus a one-line intent, in your Progress Log. If a file changed unexpectedly, stop editing it and log the drift.
- If you need an edit outside your `writePaths`, do not make it. Log it under "Amendment requests" with the file, symbol and reason.
- Do not create worktrees, commit, push or make any other git write. Never touch `crates/desktop/**`, `bins/noko-app/**`, any `Cargo.toml`, `Cargo.lock`, `formal/**`, `testdata/audit/lean-vectors.jsonl`, `testdata/audit/theorems.toml`, the traceability ledgers, `defects.toml`, `gaps.toml`, `drift.toml` or `signoff.toml`.
- Do not run `cargo fmt` for the whole workspace. Use `mise exec -- cargo fmt -p <crate>` only on your own crate, and only when no sibling plan in your wave owns files in that crate. Otherwise check with `mise exec -- rustfmt --check --edition 2024 <owned files>`.
- Cargo invocation prefix: `CARGO_TERM_QUIET=true CARGO_BUILD_JOBS=4 TMPDIR="$(cd target/CUTOVER-FIX/run3/tmp && pwd -P)" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo ...`, with `--profile low-mem` for nextest. Run `mkdir -p target/CUTOVER-FIX/run3/tmp` first. Never use `--workspace` or `--release`. Do not override CARGO_HOME, CARGO_TARGET_DIR or CARGO_BUILD_BUILD_DIR.
- Write logs as `target/CUTOVER-FIX/run3/<plan-id>-<step>.log`, ending with `EXIT_STATUS=<n>`. An incomplete log is not a pass.
- Every `.rs` file must stay under 1,000 lines. `crates/tooling/noko-parity/src/cli.rs` is at 986 lines, so edits there must be net-negative.
- Leave unrelated `vemna` strings in runtime crates untouched.
