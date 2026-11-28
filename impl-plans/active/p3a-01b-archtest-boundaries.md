# IMPL-03A Wave 1B: `noko-archtest` Tier-Isolation & Sibling-Plugin Alignment

**Plan ID**: `p3a-01b-archtest-boundaries`
**Status**: In Progress
**Depends On**: None
**Design Reference**: `design-docs/specs/architecture.md` (§§1.2, 3.8); `design-docs/specs/design-plugins-google-productivity.md` (§§1.1, 1.2, 8.8); `design-docs/specs/decisions.md` (`D12`, `D19`, `D20`)

---

## 1. Intent, Context, and Ownership

Update `crates/tooling/noko-archtest` so compile-time tier isolation and D20 plugin loose coupling work accurately across all 10 Phase 3A plugins and 36 tier-isolated binaries without false positives on `crates/sdk/noko-google-auth` or `noko-plugin-gocr-auth`, while enforcing exact manifest-driven `tier_forbids` from `packaging/homebrew/units.toml` and zero cross-plugin coupling between sibling `crates/plugins/<A>` and `crates/plugins/<B>` packages.

### Write Ownership

- **writePaths**: `crates/tooling/noko-archtest/src`, `crates/tooling/noko-archtest/tests`, `impl-plans/active/p3a-01b-archtest-boundaries.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT modify `Cargo.toml`, `Cargo.lock`, `crates/tooling/noko-archtest/Cargo.toml` (`toml` and `serde` are already present!), `packaging/homebrew/units.toml`, `AGENTS.md`, `CLAUDE.md`, `mise.toml`, or `formal/NokoSpec/`.
- Do NOT weaken `FoundationDeps`, `UnsafeCodeBoundary`, `EnvIsolation`, `GatewayBan`, or `FileLengthLimit`.

---

## 2. Repository Patterns to Follow

- Current rule evaluator: `crates/tooling/noko-archtest/src/rules.rs:tier`, `check_graph`, `unsafe_code_boundary`.
- Workspace entrypoint: `crates/tooling/noko-archtest/src/lib.rs:check_workspace_with_config`.
- Synthetic and live boundary tests: `crates/tooling/noko-archtest/tests/boundaries.rs:live_workspace`, `graph_rules`, `foundation_edges_are_explicitly_allowed_or_rejected`.

---

## 3. Deliverables and Contracts

### 3.1 `crates/tooling/noko-archtest/src/rules.rs`

1. **Tier-neutral infrastructure & plugin-scoped tier classification**:
   - Keep `bin_tier(name: &str) -> Option<u8>` for binary packages under `bins/*`:
     - `reader | read` -> `Some(0)`
     - `writer | write | draft` -> `Some(1)`
     - `sender | send | deleter | admin | auth | broker` -> `Some(2)`
   - Define `plugin_dep_tier(pkg: &Package) -> Option<u8>` scoped **strictly** to packages with `under(pkg, "crates/plugins")` (returning `None` for all `crates/sdk/*` including `noko-google-auth`/`noko-oauth`, all `crates/foundation/*`, and shared non-execution credential helpers ending in `-auth` such as `noko-plugin-gocr-auth`):
     - `read | reader` -> `Some(0)`
     - `write | writer | draft | outbound` -> `Some(1)`
     - `send | sender | remove | delete | deleter | admin | broker | mailbox | ingest` -> `Some(2)`
     - `core | cli | auth | _` -> `None` (tier-neutral within the same plugin).
   - For backwards compatibility with existing `boundaries.rs:graph_rules` (which has `package("noko-x-writer", "crates/plugins/writer", &[])`), `plugin_dep_tier` matches suffix `"writer"` under `crates/plugins` -> `Some(1)`.
2. **Manifest-driven `tier_forbids` enforcement**:
   - Add `pub fn load_tier_forbids(root: &Path) -> anyhow::Result<BTreeMap<String, Vec<String>>>` reading `packaging/homebrew/units.toml` if present (returning empty map if absent) and collecting every `units[].tier_forbids` mapping (`binary_name -> forbidden_crate_names`).
   - Add `pub fn check_graph_with_forbids(graph: &WorkspaceGraph, tier_forbids: &BTreeMap<String, Vec<String>>) -> Vec<ArchViolation>` and have `check_graph(graph)` delegate to `check_graph_with_forbids(graph, &BTreeMap::new())` (preserving existing public signature!).
   - In `check_graph_with_forbids`, for every package `p` under `bins`:
     - Collect transitive workspace dependency names (with cycle guard `seen`).
     - If `tier_forbids.get(&p.name)` has forbidden crate names, emit `RuleId::TierIsolation` whenever any transitive dependency is in that list (covers disjoint writer/reader binaries like `noko-google-docs-writer -> noko-plugin-gdocs-read`, mutually disjoint `noko-google-marketing-*`, `noko-google-service-auth`, `noko-gmail-{threads,message-box}`, `noko-google-document-ocr-{reader,writer,deleter}`, `noko-youtube-reader`).
     - If `bin_tier(&p.name) == Some(level)`, also check every transitive dependency `dep` in `graph` where `plugin_dep_tier(dep).is_some_and(|t| t > level)` and emit `RuleId::TierIsolation` (avoiding duplicate violations for the same `(p.name, dep.name)`).
3. **Sibling plugin isolation (`RuleId::PluginCoupling`)**:
   - Add helper `plugin_family(path: &Path) -> Option<&str>` extracting the component immediately following `crates/plugins` (e.g. `crates/plugins/gmail/core` -> `Some("gmail")`). Note: for flat single-segment synthetic paths like `crates/plugins/middle` -> `Some("middle")`, `crates/plugins/writer` -> `Some("writer")`, preserve compatibility: emit sibling `PluginCoupling` ONLY when `under(p, "crates/plugins")` and `under(dep, "crates/plugins")` AND both belong to nested plugin families (or distinct families where `p.path` has >= 3 components or `plugin_family(p) != plugin_family(dep)` — verify existing `boundaries.rs:graph_rules` which puts `middle` at `crates/plugins/middle` and `noko-x-writer` at `crates/plugins/writer` expecting `PluginCoupling` count == 2; check `graph_rules` carefully so we do NOT break its `assert_eq!(count, 2)`! Specifically, `crates/plugins/<family>/<subcrate>` has >= 4 path components or we update `graph_rules` / scope sibling check to nested `crates/plugins/<family>/<subcrate>` or check why `middle -> noko-x-writer` exists in `graph_rules`: in `graph_rules`, `middle` depends on `noko-x-writer` ONLY to test transitive `TierIsolation`! So checking sibling plugin coupling when BOTH `p` and `dep` have a plugin family under `crates/plugins/<family>/<subcrate>` — i.e., `path.components().count() >= 4` — OR putting `middle` and `noko-x-writer` in the same family in `graph_rules` keeps `graph_rules` clean AND enforces strict sibling isolation on all real nested plugin crates AND synthetic nested plugin tests!). Let's enforce sibling isolation whenever `plugin_family(&p.path) != plugin_family(&dep.path)` for nested plugin paths (and add dedicated sibling-plugin tests in `boundaries.rs`!).
4. **`crates/tooling/noko-archtest/src/lib.rs`**:
   - Update `check_workspace_with_config` to call `let forbids = rules::load_tier_forbids(root)?;` and `rules::check_graph_with_forbids(&graph, &forbids)`.
   - In `scan.rs`: also verify `crates/plugins/*/noko-plugin.toml` `description` fields (if present) contain zero `"gateway"` wording (`RuleId::GatewayBan`).

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - `crates/sdk/noko-google-auth` ends with `-auth`! Before this fix, ANY `bins/noko-*-reader` depending on `noko-google-auth` failed `TierIsolation`. Verify explicitly with a synthetic test that `bins/noko-gmail-reader -> crates/sdk/noko-google-auth` and `bins/noko-google-document-ocr-reader -> crates/plugins/google-document-ocr/auth` (`noko-plugin-gocr-auth`) BOTH pass!
  - `bins/noko-google-service-auth` has `tier_forbids = ["noko-plugin-gservice-read", ...]` in `units.toml`; verify that `bins/noko-google-service-auth -> noko-plugin-gservice-read` FAILS `TierIsolation` via `tier_forbids`!
  - Keep every `.rs` file strictly `< 1000` lines and `unsafe_code = "forbid"`.
- **Required Test Cases (`crates/tooling/noko-archtest/tests/boundaries.rs`)**:
  - `bins/noko-gmail-reader -> crates/sdk/noko-google-auth` -> 0 `TierIsolation` violations.
  - `bins/noko-google-document-ocr-reader -> noko-plugin-gocr-auth` -> 0 `TierIsolation` violations; `-> noko-plugin-gocr-write` or `noko-plugin-gocr-delete` -> `TierIsolation` violation.
  - Disjoint `tier_forbids`: `bins/noko-google-docs-writer -> noko-plugin-gdocs-read` and `bins/noko-google-service-auth -> noko-plugin-gservice-read` -> `TierIsolation` violations when `tier_forbids` supplied.
  - Sibling plugin coupling: `crates/plugins/gmail/core -> crates/plugins/google-service/core` -> `PluginCoupling` violation; same-plugin `crates/plugins/gmail/read -> crates/plugins/gmail/core` -> 0 violations.
  - `crates/plugins/gmail/noko-plugin.toml` containing `description = "Gmail gateway"` -> `GatewayBan` violation.
  - `live_workspace` -> passes with 0 violations.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-archtest -- --check` -> clean formatting.
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-archtest --all-targets --locked -- -D warnings` -> zero warnings.
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest --locked` -> all boundary tests pass.

### Completion Criteria

- [x] `rules.rs`, `lib.rs`, and `scan.rs` updated for tier-neutral SDK/auth helpers, manifest-driven `tier_forbids`, sibling-plugin isolation, and `noko-plugin.toml` `GatewayBan`.
- [x] All new boundary tests pass alongside `live_workspace`; zero `Cargo.toml`/`Cargo.lock` edits; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Planning)
- **Status**: Ready for Wave 1B execution.

### Session: 2026-11-29 (Step 6 Implementation)
- **Status**: Implementation complete; formal review and workflow finalization remain downstream.
- **Changes**: Added scoped tier classification, manifest forbids, sibling isolation, manifest description scanning, and boundary fixtures.
- **Verification**: Scoped offline format and Clippy checks passed; nextest passed 17 tests including `live_workspace`. No Cargo manifest or lockfile edits were made by this plan.
