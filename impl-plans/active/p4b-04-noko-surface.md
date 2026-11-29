# IMPL-04B Wave 2: Zero-Dependency Control-Surface Parity Catalog (noko-surface)

**Plan ID**: `p4b-04-noko-surface`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p4-specialist-surface-observe.md` (TASK-005, TASK-006 surface portion)
**Depends On**: `p4b-01-workspace-scaffolds-archtest`
**Design Reference**: `design-docs/specs/design-workflow-runner.md` (§2 Rule 6, §10.3, §12 `U-P4-07`); `design-docs/specs/command.md` (§4); `design-docs/specs/decisions.md` (`D12`, `D14`, `D16`, `D19`, `D20`, `D21`)

---

## 1. Intent, Context, and Ownership

Implement `crates/core/noko-surface` as a **strictly zero-dependency** (empty `[dependencies]`: zero workspace `noko-*` and zero external crates) static control-surface parity catalog and verifier covering all supported CLI, GraphQL, Web API, and Library operations from `design-docs/specs/command.md` and `design-docs/specs/design-workflow-runner.md` §10.3.

### Write Ownership

- **writePaths**: `crates/core/noko-surface/src`, `crates/core/noko-surface/tests`, `impl-plans/active/p4b-04-noko-surface.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT edit `Cargo.toml`, `Cargo.lock`, or add ANY dependency to `crates/core/noko-surface/Cargo.toml` (`IMPL-04B-DR-03`).
- Do NOT include `kaiba`, `monja`, Swift migration bookkeeping (`SwiftDeletionReadiness`, `SwiftPackagingReadiness`), `"gateway"` user-facing wording (`D12`), `"addon"` user-facing naming (`D20`), or Apple commands (`noko-apple`, `noko-apple-reader`) as workflow plugin catalog rows (`D16`, `U-P4-07`).
- Do NOT implement Phase 6–8 CLI/GraphQL/Web runtime enumerators here; provide `check_surface` for those later test suites.
- Do NOT use `unsafe` or `std::env` in `src/`; keep every `.rs` file strictly `< 1000` lines.

---

## 2. Repository Patterns to Follow

- Authoritative `noko` CLI subcommand tree and `noko plugin` operations: `design-docs/specs/command.md` (§4).
- Umbrella specification & type sketch: `impl-plans/active/p4-specialist-surface-observe.md` (TASK-005).
- Zero-dependency crate style: `crates/foundation/noko-buildinfo/src/lib.rs`.

---

## 3. Deliverables and Contracts

Split cleanly under `crates/core/noko-surface/src/` (`lib.rs`, `model.rs`, `catalog.rs`, `catalog_rows.rs`, `parity.rs`) so every file stays well under 1,000 lines:

### 3.1 Types (`model.rs`, re-exported from `lib.rs`)

```rust
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum SurfaceKind { Cli, GraphQl, WebApi, Library }

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Availability {
    Implemented,
    Blocked { evidence: &'static str },
    Excluded { reason: &'static str },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Binding {
    Cli { path: &'static str, options: &'static [&'static str] },
    GraphQl { root: &'static str, field: &'static str },
    WebApi { method: &'static str, path: &'static str },
    Library { entry_point: &'static str },
    Skill { name: &'static str },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Operation {
    pub id: &'static str,
    pub family: &'static str,
    pub summary: &'static str,
    pub bindings: &'static [Binding],
    pub availability: &'static [(SurfaceKind, Availability)],
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParityViolation {
    pub surface: Option<SurfaceKind>,
    pub subject: String,
    pub reason: String,
}
```

### 3.2 Static Catalog (`catalog.rs`, `catalog_rows.rs`)

- `pub fn catalog() -> &'static [Operation]` returning deterministic, statically ordered catalog entries spanning supported families: `workflow`, `session`, `loop`, `plugin`, `config`, `events`, `routine`, `console`, `web`, `work`, `bot`, `remote`, `ask`, `model`, `memory`, `retention`, `package`, `observe`, `specialist`, `distributed`.
- MUST include all 11 D20 `noko plugin` commands backed by manifest actions / authorized target binding (not native bundles or node-side discovery):
  `noko plugin install`, `noko plugin uninstall`, `noko plugin update`, `noko plugin link`, `noko plugin unlink`, `noko plugin enable`, `noko plugin disable`, `noko plugin list`, `noko plugin config-dir`, `noko plugin action`, `noko plugin log`.
- Preserve deterministic catalog and GraphQL field ordering.

### 3.3 Invariant & Bijection Verifiers (`parity.rs`)

- `pub fn invariant_violations(catalog: &[Operation]) -> Vec<ParityViolation>`:
  - Rejects duplicate `Operation.id`, empty `id`/`family`/`summary`, and duplicate surface binding identities (duplicate CLI path, duplicate GraphQL `(root, field)`, duplicate WebApi `(method, path)`, duplicate Library `entry_point`).
  - Requires every `Operation` to declare exactly one `Availability` mapping per `SurfaceKind` (`Cli`, `GraphQl`, `WebApi`, `Library`) with no duplicates.
  - Enforces binding consistency: every `SurfaceKind` marked `Availability::Implemented` MUST have at least one matching `Binding` variant; `Blocked { evidence }` and `Excluded { reason }` MUST carry non-empty evidence/reason strings and MUST NOT declare a matching `Implemented` binding for that excluded/blocked surface.
  - Enforces `D12`, `D16`, `D20`, and `U-P4-07` exclusions (case-insensitive scan over `id`, `family`, `summary`, all binding strings, and availability prose):
    - Rejects `"gateway"`, `"addon"`, `"add-on"`, `"kaiba"`, `"monja"`, `"swiftdeletionreadiness"`, `"swiftpackagingreadiness"`, and any Apple workflow plugin row (`"apple"` in `plugin` family or `noko/apple*` / `noko-apple*` workflow binding).
- `pub fn check_surface(surface_kind: SurfaceKind, enumerated_ids: &[&str]) -> Vec<ParityViolation>` (plus `check_surface_against(catalog: &[Operation], surface_kind: SurfaceKind, enumerated_ids: &[&str]) -> Vec<ParityViolation>`):
  - Checks exact bijection between catalog `Operation.id`s whose `surface_kind` is `Availability::Implemented` and `enumerated_ids`.
  - Deterministically reports duplicate `enumerated_ids`, missing catalog IDs (implemented in catalog but absent from `enumerated_ids`), and extra unknown/unimplemented IDs (present in `enumerated_ids` but not `Implemented` in catalog).

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - Zero external crates: use only Rust `core`/`std` (`BTreeMap`, `BTreeSet`).
  - Make violation ordering deterministic (sort by subject/reason or preserve catalog order).
  - Never allow `"addon"` or `"gateway"` even inside `summary`, `family`, `Blocked::evidence`, or `Excluded::reason` strings (`U-P4-07`).
- **Test cases (`crates/core/noko-surface/tests/parity.rs`, input -> expected)**:
  - `invariant_violations(catalog())` returns empty `Vec` on the real catalog.
  - All 11 `noko plugin {install,uninstall,update,link,unlink,enable,disable,list,config-dir,action,log}` operations are present with `Cli` `Implemented` bindings.
  - Synthetic catalog with duplicate operation ID, duplicate CLI path, duplicate GraphQL `(root, field)`, missing `SurfaceKind` availability, `Implemented` without binding, or empty `Blocked`/`Excluded` reason -> each produces specific `ParityViolation`.
  - Synthetic leakage fixtures containing `"gateway"`, `"addon"`, `"add-on"`, `"kaiba"`, `"monja"`, `"SwiftDeletionReadiness"`, or an Apple workflow plugin row -> each produces `ParityViolation`.
  - `check_surface`: exact implemented ID set -> empty violations; missing ID, extra ID, and duplicate enumerated ID -> deterministic violations for each.
  - Catalog order stability check across repeated calls.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-surface --all-targets --locked`
- `CARGO_TERM_QUIET=true cargo fmt -p noko-surface -- --check`
- `CARGO_TERM_QUIET=true cargo clippy -p noko-surface --all-targets --locked -- -D warnings`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-surface --locked`
- `CARGO_TERM_QUIET=true cargo tree --locked --all-features -p noko-surface -e normal` -> confirms empty production dependency graph (single root crate line only).

### Completion Criteria

- [x] `noko-surface` catalog, `invariant_violations`, and `check_surface` implemented with zero dependencies
- [x] All 11 `noko plugin` commands included; zero D12/D16/D20/U-P4-07 violations on `catalog()`
- [x] All parity, leakage, and bijection tests pass; every `.rs` file is `< 1000` lines; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Plan Creation)
- Plan authored against accepted `design-docs/specs/design-workflow-runner.md` (§2 Rule 6, §10.3) and `impl-plans/active/p4-specialist-surface-observe.md` (TASK-005).
- Pending Wave 2 execution after `p4b-01-workspace-scaffolds-archtest`.

### Session: 2026-11-29 (Step 6 Implementation)
- Implemented the static catalog, invariant checks, surface bijection, and integration tests.
- Final scoped check, fmt, clippy, nextest (6 passed), and normal dependency tree gates passed with `RUSTC_WRAPPER=`; logs are under `tmp/impl-04b-p4b-core-crates/p4b-04-noko-surface/final-v4-*.log`.
- Formal reviews and integration are downstream.

### Session: 2026-11-29 (Step 6 Continuation)
- Compared command specification sections 4.1–4.17 with catalog routes and options; corrected session latest, workflow definition, sandbox run, and bot suggestion options and added regression tests.
- Scoped check, formatting, clippy, nextest (9 passed), and normal dependency tree checks passed; complete logs use the `continuation-1-` prefix under the plan evidence directory.
