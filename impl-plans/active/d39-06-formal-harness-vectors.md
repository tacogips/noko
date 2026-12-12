# Implementation Plan: D39-06 Formal Harness Adapters, Generators, and Replay Vectors

- **Plan ID**: `d39-06-formal-harness-vectors`
- **Status**: `Ready`
- **Wave**: `2`
- **Depends On**:
  - `d39-01-config-paths-core`
  - `d39-02-sqlite-workflows-schema`
  - `d39-03a-sandbox-retention-appcore`
  - `d39-05-lean-formal-specs`
- **Design References**:
  - `design-docs/specs/design-config-db-workflows.md` (§7.1, §7.2, §7.3)
  - `design-docs/specs/decisions.md` (`D39`)
- **Write Paths**:
  - `crates/tooling/noko-formal-harness/src/adapters/foundation/config_paths.rs`
  - `crates/tooling/noko-formal-harness/src/adapters/foundation/mod.rs`
  - `crates/tooling/noko-formal-harness/src/adapters/core/workflow_registry_db.rs`
  - `crates/tooling/noko-formal-harness/src/adapters/core/session_store.rs`
  - `crates/tooling/noko-formal-harness/src/adapters/core/mod.rs`
  - `crates/tooling/noko-formal-harness/src/adapters/services_platform/container_selection.rs`
  - `crates/tooling/noko-formal-harness/src/adapters/services_platform/media_tool_container.rs`
  - `crates/tooling/noko-formal-harness/tests/session_migration.rs`
  - `crates/tooling/noko-formal-harness/tests/interop_session.rs`
  - `crates/tooling/noko-formal-harness/src/gen/foundation/config_paths.rs`
  - `crates/tooling/noko-formal-harness/src/gen/foundation/mod.rs`
  - `crates/tooling/noko-formal-harness/src/gen/core/workflow_registry_db.rs`
  - `crates/tooling/noko-formal-harness/src/gen/core/session_store.rs`
  - `crates/tooling/noko-formal-harness/src/gen/core/mod.rs`
  - `crates/tooling/noko-formal-harness/src/gen/services_platform/container_selection.rs`
  - `testdata/formal/Foundation.ConfigPaths.jsonl`
  - `testdata/formal/Foundation.ConfigPaths.manifest.json`
  - `testdata/formal/Core.WorkflowRegistryDb.jsonl`
  - `testdata/formal/Core.WorkflowRegistryDb.manifest.json`
  - `testdata/formal/Core.SessionStore.jsonl`
  - `testdata/formal/Core.SessionStore.manifest.json`
  - `testdata/formal/Services.ContainerSelection.jsonl`
  - `testdata/formal/Services.ContainerSelection.manifest.json`
  - `testdata/formal/registry.json`
  - `formal/.lake`
  - `target/d39-build/d39-06-formal-harness-vectors`
- **Shared Paths**: `[]`
- **Artifact Roots**:
  - `formal/.lake`
  - `target/d39-build/d39-06-formal-harness-vectors`

## 1. Intent & Repository Context

Connect the four new/updated Wave 1 Lean 4 specs (`Foundation.ConfigPaths`, `Core.WorkflowRegistryDb`, `Core.SessionStore` gen 15, `Services.ContainerSelection` config overrides) to their live Rust implementations in `noko-cliargs`, `noko-store-sqlite`, and `noko-sandbox` through `noko-formal-harness`, regenerate only the affected replay vectors and `testdata/formal/registry.json`, and achieve a green full `mise run formal:verify` gate.

## 2. Non-Goals & Forbidden Changes

- Do NOT regenerate unrelated `testdata/formal/*.jsonl` files outside the 4 modules listed in `Write Paths`.
- Do NOT add exemptions (`AdapterKind::Exempt`) for any new D39 executable oracle entrypoint; bind them directly to `noko_cliargs::config_paths`, `noko_store_sqlite::workflows`, and `noko_sandbox::DefaultContainerOverrides`.
- Do NOT modify `Cargo.toml`, `Cargo.lock`, `.gitleaks.toml`, or `testdata/audit/signoff.toml`.

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `crates/tooling/noko-formal-harness/src/adapters/foundation/cli_args.rs`, `crates/tooling/noko-formal-harness/src/adapters/core/session_store.rs`, `crates/tooling/noko-formal-harness/src/gen/core/session_store.rs`.

1. `crates/tooling/noko-formal-harness/src/adapters/foundation/{config_paths.rs,mod.rs}` & `gen/foundation/{config_paths.rs,mod.rs}`:
   - Bind `Foundation.ConfigPaths.{isValidAbsPath,resolveConfigPath,resolveRuntimePaths}` directly to `noko_cliargs::config_paths::{is_valid_abs_path,resolve_config_path,resolve_runtime_paths}`.
   - Include deterministic generator cases covering XDG precedence, empty/absent XDG falling back to HOME, invalid relative/traversal XDG failing closed without fallback, missing HOME, relative config overrides, `app..data` valid paths, and ad-hoc env non-interference.
2. `crates/tooling/noko-formal-harness/src/adapters/core/{workflow_registry_db.rs,mod.rs}` & `gen/core/{workflow_registry_db.rs,mod.rs}`:
   - Bind `Core.WorkflowRegistryDb.{validWorkflowId,isHex64,isCompactJson,admitWorkflow,ownerValid,isVisibleTo,registerUserWorkflow,updateUserWorkflow,deleteUserWorkflow,syncPackageInstall,syncPackageUpdate,syncPackageRemove,lookupActiveWorkflow}` to `noko_store_sqlite::workflows::model`.
   - Include ALL 7 mandatory contract cases from `design-config-db-workflows.md` §7.2:
     1. Malformed compact-looking text (`"x"`, `"{bad}"`) -> rejected.
     2. Valid pretty-printed JSON -> admitted & compacted; rejected directly by `isCompactJson`.
     3. Valid JSON with inner string spaces (`"hello   world"`) -> preserved verbatim in compact output.
     4. Valid definition + payload referencing an unknown node ID -> rejected atomically, DB unchanged.
     5. Valid definition + payload containing unsupported `"provider"` field -> rejected atomically, DB unchanged.
     6. Embedded-NUL workflow ID (`"a\u0000b"`) -> rejected.
     7. Two distinct projects A and B with same-named package `demo` (`a` in A, `b` in B) -> removing `demo` in B deletes only `b`; looking up `a` from B returns `none`.
3. `crates/tooling/noko-formal-harness/src/{adapters,gen}/core/session_store.rs` & `tests/{session_migration.rs,interop_session.rs}`:
   - Update expected generation constants/generators from `14` to `15` and registered sources to include `14`, and update hardcoded target generation `14` assertions in `tests/session_migration.rs` (`lines 27, 30, 53, 105, 106`) and `tests/interop_session.rs` (`line 123`) to `15` (`policy::CURRENT_GENERATION`).
4. `crates/tooling/noko-formal-harness/src/{adapters,gen}/services_platform/container_selection.rs` & `adapters/services_platform/media_tool_container.rs`:
   - Replace `EnvMap` `NOKO_DEFAULT_CONTAINER_*` insertion in `container_selection.rs` with `noko_sandbox::DefaultContainerOverrides { profile, runtime, image }` passed to `ContainerRegistry::resolve`, and update `media_tool_container.rs:85` to pass `&DefaultContainerOverrides::default()` to `ContainerRegistry::default().resolve(...)`.
5. `testdata/formal/`:
   - Generate/update ONLY the 4 module `.jsonl`/`.manifest.json` pairs and `testdata/formal/registry.json` via `noko-formal-vectors`.

## 4. Key Pitfalls & What Not To Do

- `mise run formal:verify` runs BOTH `verify-manifest` AND `live_registry_matches_snapshot` against `testdata/formal/registry.json`. Remember to regenerate the registry snapshot and update the manifest for the 4 affected modules without dirtying unrelated module vectors!
- Pass exact module filters to `noko-formal-vectors generate` (e.g., `--module Foundation.ConfigPaths --module Core.WorkflowRegistryDb --module Core.SessionStore --module Services.ContainerSelection`) so unrelated `.jsonl` files remain untouched.

## 5. Test Cases

- Live oracle differential runs pass across all 4 modules (`Foundation.ConfigPaths`, `Core.WorkflowRegistryDb`, `Core.SessionStore`, `Services.ContainerSelection`).
- `live_registry_matches_snapshot` passes with exit `0`.
- `noko-formal-vectors verify-manifest` passes with exit `0`.
- Full `mise run formal:verify` passes with `coverage_missing_modules=none audit_violations=none manifest_stale=false registry_drift=false`.

## 6. Verification Commands

- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-06-formal-harness-vectors" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-06-formal-harness-vectors/build" mise run formal:verify` — exit `0`, zero warnings, zero `sorry`/`admit`, `coverage_missing_modules=none audit_violations=none manifest_stale=false registry_drift=false`.
- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-06-formal-harness-vectors" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-06-formal-harness-vectors/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 NOKO_FORMAL_ORACLE=1 NOKO_FORMAL_CASES=256 mise exec -- cargo nextest run -p noko-formal-harness -E 'test(config_paths) | test(workflow_registry_db) | test(session_store) | test(container_selection) | test(media_tool_container) | test(session_migration) | test(interop_session) | test(live_registry_matches_snapshot)'` — exit `0`.
- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-06-formal-harness-vectors" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-06-formal-harness-vectors/build" mise exec -- cargo clippy -p noko-formal-harness --all-targets -- -D warnings` — exit `0`.
- `CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko-formal-harness -- --check` — exit `0`.

## 7. Completion Criteria

- [ ] All 4 harness adapters and generators implemented and passing live oracle differential tests.
- [ ] All 7 mandatory `Core.WorkflowRegistryDb` contract cases explicitly covered in `gen/core/workflow_registry_db.rs`.
- [ ] Only the 4 affected `testdata/formal/*` vector/manifest pairs and `registry.json` updated.
- [ ] `mise run formal:verify` exits `0` cleanly.

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 1)

- **Decision**: Authorized `formal/.lake` in `writePaths` and `artifactRoots` for Wave 2 `d39-06-formal-harness-vectors` (sequentially ordered after Wave 1 `d39-05-lean-formal-specs` via `dependsOn`) so `mise run formal:verify` (which invokes `lake build`) is authorized to update generated Lake build outputs without blocking.

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 2)

- **Decision**: Preventively authorized disjoint `target/d39-build/d39-06-formal-harness-vectors` in both `writePaths` and `artifactRoots` alongside `formal/.lake`, and updated §6 verification commands (including `mise run formal:verify`) to set `NOKO_SCCACHE=0`, `CARGO_TARGET_DIR="$PWD/target/d39-build/d39-06-formal-harness-vectors"`, and `CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-06-formal-harness-vectors/build"` so all Cargo outputs and Lean outputs stay strictly inside this plan's authorized artifact roots with zero `sccache` stalls.

## Progress Log

- _Pending Wave 2 execution._
