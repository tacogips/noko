# Implementation Plan: D39-03A Sandbox, Adapter, Server Container Overrides, and App-Core Alignment

- **Plan ID**: `d39-03a-sandbox-retention-appcore`
- **Status**: `Ready`
- **Wave**: `1`
- **Depends On**: `[]`
- **Design References**:
  - `design-docs/specs/design-config-db-workflows.md` (§2.3, §6.2, §8)
  - `design-docs/specs/decisions.md` (`D39`)
- **Write Paths**:
  - `crates/services/noko-sandbox/src/registry.rs`
  - `crates/services/noko-sandbox/src/registry/store.rs`
  - `crates/services/noko-sandbox/src/workflow.rs`
  - `crates/services/noko-sandbox/src/lib.rs`
  - `crates/services/noko-sandbox/src/container_run/tests.rs`
  - `crates/services/noko-sandbox/src/container_run/desktop/tests.rs`
  - `crates/services/noko-sandbox/src/mount_broker/custody/tests/provision_fixture.rs`
  - `crates/services/noko-sandbox/tests/container_registry.rs`
  - `crates/services/noko-sandbox/tests/container_registry_store.rs`
  - `crates/services/noko-sandbox/tests/container_storage.rs`
  - `crates/services/noko-sandbox/tests/container_engine_profile.rs`
  - `crates/services/noko-sandbox/tests/workflow_container.rs`
  - `crates/services/noko-sandbox/tests/apple_container_admission.rs`
  - `crates/services/noko-sandbox/tests/apple_plugin_projection.rs`
  - `crates/services/noko-sandbox/tests/apple_container_live.rs`
  - `crates/services/noko-sandbox/tests/apple_media_live.rs`
  - `crates/services/noko-sandbox/tests/d22_real_oci.rs`
  - `crates/services/noko-sandbox/tests/d22_registered_stage.rs`
  - `crates/services/noko-adapter/src/native_binding.rs`
  - `crates/services/noko-adapter/src/native/tests.rs`
  - `crates/services/noko-adapter/src/native/tests/binding_tests.rs`
  - `crates/services/noko-adapter/src/native/tests/broker_tests.rs`
  - `crates/services/noko-adapter/src/native/broker/preflight_tests.rs`
  - `crates/services/noko-adapter/tests/native_apple_container.rs`
  - `crates/services/noko-adapter/tests/d22_engine_acceptance.rs`
  - `crates/services/noko-graphql/src/execution/native_dispatch.rs`
  - `crates/services/noko-graphql/tests/native_execution.rs`
  - `crates/services/noko-server/src/builtin_execution.rs`
  - `crates/services/noko-server/src/builtin_execution/native_host.rs`
  - `crates/services/noko-server/src/builtin_execution/native_host/apple_tests.rs`
  - `crates/services/noko-server/src/builtin_execution/media/config.rs`
  - `crates/services/noko-server/src/builtin_execution/media/container.rs`
  - `crates/services/noko-server/src/builtin_execution/media/mod.rs`
  - `crates/services/noko-server/src/builtin_execution/media/tool_probe.rs`
  - `crates/services/noko-server/src/builtin_execution/media/grant_validation_tests.rs`
  - `crates/services/noko-server/src/builtin_execution/command_tests/media_container_fixture.rs`
  - `crates/services/noko-server/src/workflow_ops/private_workflow/launcher.rs`
  - `crates/services/noko-server/tests/native_keys.rs`
  - `crates/services/noko-server/tests/catalog_claimed_launch.rs`
  - `crates/services/noko-server/tests/phase6_domains_http/inline_builtin/cancellation_test.rs`
  - `crates/services/noko-server/tests/phase6_domains_http/inline_builtin/container_test.rs`
  - `crates/services/noko-server/tests/phase6_domains_http/inline_builtin/container_test/native.rs`
  - `crates/services/noko-server/tests/phase6_domains_http/inline_builtin/container_test/native/interruption.rs`
  - `crates/services/noko-server/tests/phase6_domains_http/inline_builtin/catalog_handover_test.rs`
  - `crates/services/noko-server/tests/phase6_domains_http/inline_builtin/work_lifecycle_test.rs`
  - `crates/services/noko-server/tests/support/container_media_tools.rs`
  - `crates/app/noko-app-core/src/paths.rs`
  - `crates/app/noko-app-core/src/editor.rs`
  - `crates/app/noko-app-core/tests/paths.rs`
  - `crates/app/noko-app-core/tests/vendor_profiles.rs`
  - `target/d39-build/d39-03a-sandbox-retention-appcore`
- **Shared Paths**: `[]`
- **Artifact Roots**:
  - `target/d39-build/d39-03a-sandbox-retention-appcore`

## 1. Intent & Repository Context

Remove the three ad-hoc container default environment variables (`NOKO_DEFAULT_CONTAINER_PROFILE`, `NOKO_DEFAULT_CONTAINER_RUNTIME`, `NOKO_DEFAULT_CONTAINER_IMAGE`) from `noko-sandbox` in favor of a typed config-sourced `DefaultContainerOverrides` struct populated from `[sandbox.default_container]` in `~/.config/noko/config.toml`; propagate the updated `ContainerRegistry::resolve`, `resolve_workflow_sandbox`, `resolve_workflow_execution`, and `resolve_workflow_selection` signatures across every caller in `noko-sandbox`, `noko-adapter`, and `noko-server`; and remove legacy `workflows/editable` filesystem assumptions from `noko-app-core`. (`noko-retention/src/store_layout.rs` lives in `d39-02` so Wave 1 has zero inter-plan dependencies.)

## 2. Non-Goals & Forbidden Changes

- Do NOT remove the child-environment scrubbing prefix `"NOKO_DEFAULT_CONTAINER_"` in `crates/services/noko-sandbox/src/policy.rs` (that is an outbound child-env denylist, not an env-var reader).
- Do NOT touch `crates/core/noko-retention/`, `crates/core/noko-pkg/`, `crates/core/noko-store-sqlite/`, `src/`, `Cargo.toml`, `.gitleaks.toml`, or `testdata/audit/signoff.toml`.
- Keep every touched `.rs` file strictly under `1000` lines with `#![forbid(unsafe_code)]`.

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `crates/services/noko-sandbox/src/registry.rs:ContainerRegistry::resolve`, `crates/services/noko-sandbox/src/workflow.rs:resolve_workflow_sandbox`.

1. `crates/services/noko-sandbox/src/{registry.rs,registry/store.rs,workflow.rs,lib.rs}`:
   - Delete `DEFAULT_RUNTIME`, `DEFAULT_IMAGE`, and `DEFAULT_PROFILE` env-var constants and all `env.get(...)` lookups for `NOKO_DEFAULT_CONTAINER_*` in `registry.rs`.
   - Define and re-export:
     `#[derive(Debug, Clone, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)] pub struct DefaultContainerOverrides { pub profile: Option<String>, pub runtime: Option<String>, pub image: Option<String> }`
   - Replace `env: &EnvMap` override resolution on `ContainerRegistry::resolve`, `ContainerRegistry::resolve_container_mode`, `ContainerRegistryStore` helpers (`registry/store.rs:265`), and workflow helpers in `src/workflow.rs` (`resolve_workflow_sandbox`, `resolve_workflow_execution`, `resolve_workflow_selection`) with `overrides: &DefaultContainerOverrides`, preserving identical fail-closed validation semantics (unknown profile denied, conflicting profile + runtime denied, invalid runtime syntax denied, concrete selection ignores defaults/overrides, profile selection ignores default overrides).
   - Update all `noko-sandbox` unit and integration tests listed in `Write Paths` to pass `&DefaultContainerOverrides` instead of inserting `NOKO_DEFAULT_CONTAINER_*` into `EnvMap`.
2. `crates/services/noko-adapter/src/native_binding.rs` & `noko-adapter` tests:
   - Replace `env: &EnvMap` with `overrides: &DefaultContainerOverrides` on `bind_native_node`, `bind_native_node_with_apple_admission`, and `bind_native_node_inner`, propagating `overrides` into `ContainerRegistry::resolve_workflow_sandbox` / `resolve_workflow_execution` (`native_binding.rs:151,193`).
   - Update all `noko-adapter` tests: `native/tests.rs`, `native/tests/{binding_tests.rs,broker_tests.rs}`, `native/broker/preflight_tests.rs`, `tests/native_apple_container.rs`, and `tests/d22_engine_acceptance.rs`.
3. `crates/services/noko-graphql/`:
   - `src/execution/native_dispatch.rs` (currently `988` lines — keep edits strictly line-neutral so it remains `< 1000` lines): replace `NativeInputs.environment: EnvMap` with `pub default_container: noko_sandbox::DefaultContainerOverrides`, and pass `&inputs.default_container` to `bind_native_node` and `bind_native_node_with_apple_admission`.
   - `tests/native_execution.rs`: update `NativeInputs` construction to supply `default_container: DefaultContainerOverrides::default()`.
4. `crates/services/noko-server/`:
   - `src/builtin_execution.rs` (`NativeServerConfig`) and `src/builtin_execution/native_host.rs` (`ServerNativeHost::from_host_config`, `ServerNativeHost::from_qualified_host_config`, `copy_inputs`): replace `environment: EnvMap` with `default_container: DefaultContainerOverrides`.
   - Update all `noko-server` callers and tests: `src/builtin_execution/native_host/apple_tests.rs`, `src/builtin_execution/media/{config.rs,container.rs,mod.rs,tool_probe.rs,grant_validation_tests.rs}`, `src/builtin_execution/command_tests/media_container_fixture.rs`, `src/workflow_ops/private_workflow/launcher.rs` (`ContainerLauncher::new` taking `overrides: &DefaultContainerOverrides`), `tests/native_keys.rs`, `tests/catalog_claimed_launch.rs`, `tests/phase6_domains_http/inline_builtin/{cancellation_test.rs,container_test.rs,container_test/native.rs,container_test/native/interruption.rs,catalog_handover_test.rs,work_lifecycle_test.rs}`, and `tests/support/container_media_tools.rs`.
5. `crates/app/noko-app-core/src/{paths.rs,editor.rs}` & `tests/{paths.rs,vendor_profiles.rs}`:
   - Remove `self.app_root.join("workflows/editable")` and `self.app_root.join("workflows")` from `HostPaths::ensure_layout` in `paths.rs`; add negative assertion in `tests/paths.rs` confirming neither directory is created.
   - Replace filesystem `workflows/editable` storage in `editor.rs` (`EditableCopies`) with a DB/callback-backed in-memory adapter (`EditableCopies::new()` backed by `std::sync::RwLock<BTreeMap<String, Vec<u8>>>` with zero filesystem `workflows/editable` I/O, preserving `validate(id)` and `create`/`list`/`read`/`remove` methods), and update `tests/vendor_profiles.rs` (`editable_copy_roundtrip`) to exercise the non-filesystem `EditableCopies` API.

## 4. Key Pitfalls & What Not To Do

- **Near-1000-line file cap (`F-D39-PLAN-07`)**: `crates/services/noko-sandbox/tests/apple_container_admission.rs` (`997` lines) and `crates/services/noko-graphql/src/execution/native_dispatch.rs` (`988` lines) are both near the `1000`-line limit. Keep edits to both files strictly line-neutral or shorter so every touched `.rs` file remains strictly `< 1000` lines!
- Preserve exact fail-closed validation behavior for `DefaultContainerOverrides` (empty string `""` or invalid runtime name fails closed, matching `Services.ContainerSelection` theorems).
- Verify ZERO remaining callers of `ContainerRegistry::resolve*` or `resolve_workflow_*` in `noko-sandbox`, `noko-adapter`, or `noko-server` still pass `&EnvMap`.

## 5. Test Cases

- `ContainerRegistry::resolve` with `DefaultContainerOverrides { profile: Some("missing"), .. }` -> `Err` (unknown profile denied).
- `ContainerRegistry::resolve` with `DefaultContainerOverrides { profile: Some("p"), runtime: Some("podman"), .. }` when profile `p` uses `docker` -> `Err` (conflicting runtime denied).
- `ContainerRegistry::resolve` with concrete target ignores invalid `DefaultContainerOverrides`.
- `noko-adapter` binding/broker tests and `noko-server` media container / launcher tests compile and pass with `DefaultContainerOverrides`.
- `HostPaths::ensure_layout` creates `operator`, `plugin`, `logs`, `profiles`, `containers` and does NOT create `workflows/editable`.

## 6. Verification Commands

- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-03a-sandbox-retention-appcore" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-03a-sandbox-retention-appcore/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-sandbox -p noko-adapter -p noko-graphql -p noko-app-core -E 'test(container) | test(registry) | test(binding) | test(broker) | test(preflight) | test(native) | test(paths) | test(editor) | test(editable_copy)'` — exit `0`.
- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-03a-sandbox-retention-appcore" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-03a-sandbox-retention-appcore/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-server -E 'test(media) | test(launcher) | test(container_test) | test(grant_validation) | test(native_keys) | test(apple_admission)'` — exit `0`.
- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-03a-sandbox-retention-appcore" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-03a-sandbox-retention-appcore/build" mise exec -- cargo clippy -p noko-sandbox -p noko-adapter -p noko-graphql -p noko-server -p noko-app-core --all-targets -- -D warnings` — exit `0`.
- `CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko-sandbox -p noko-adapter -p noko-graphql -p noko-server -p noko-app-core -- --check` — exit `0`.

## 7. Completion Criteria

- [ ] Zero `NOKO_DEFAULT_CONTAINER_{PROFILE,RUNTIME,IMAGE}` reads remain in `noko-sandbox`, `noko-adapter`, `noko-graphql`, or `noko-server`.
- [ ] Every caller of `ContainerRegistry::resolve`, `resolve_workflow_sandbox`, `resolve_workflow_execution`, `resolve_workflow_selection`, `bind_native_node*`, `NativeInputs`, `NativeServerConfig`, and `ServerNativeHost::from_*` in those four crates uses `DefaultContainerOverrides`.
- [ ] `noko-app-core` removes `workflows/editable` assumptions and `tests/{paths,vendor_profiles}.rs` pass.
- [ ] All touched `.rs` files `< 1000` lines (specifically `apple_container_admission.rs` and `native_dispatch.rs`); scoped nextest, clippy, and fmt pass across all 5 crates.

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 1)

- **Blocker addressed**: `bind_native_node`, `NativeInputs`/`ServerNativeHost`, and `EditableCopies` callers in `noko-app-core`, `noko-adapter`, `noko-graphql`, and `noko-server` lay outside `d39-03a`'s original `writePaths`.
- **Decision**: Authorized all exact affected caller and test paths in `d39-03a-sandbox-retention-appcore`'s `writePaths`: `crates/app/noko-app-core/tests/{paths.rs,vendor_profiles.rs}`, `crates/services/noko-adapter/src/native/broker/preflight_tests.rs`, `crates/services/noko-graphql/{src/execution/native_dispatch.rs,tests/native_execution.rs}`, and `crates/services/noko-server/{src/builtin_execution.rs,src/builtin_execution/native_host.rs,src/builtin_execution/native_host/apple_tests.rs,src/builtin_execution/media/grant_validation_tests.rs,tests/native_keys.rs,tests/catalog_claimed_launch.rs,tests/phase6_domains_http/inline_builtin/cancellation_test.rs,tests/phase6_domains_http/inline_builtin/container_test.rs,tests/phase6_domains_http/inline_builtin/catalog_handover_test.rs,tests/phase6_domains_http/inline_builtin/work_lifecycle_test.rs}` (disjoint from all other plans). Pinned `NativeInputs.default_container`, `NativeServerConfig.default_container`, `ServerNativeHost::from_*`, and non-filesystem `EditableCopies` signatures, and added `-p noko-graphql` to verification commands.

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 2)

- **Blocker addressed**: `artifactRoots` was empty while Cargo verification writes generated outputs under `target/` and `~/.cargo/config.toml`'s configured `build-dir`, and `sccache` stalled in sandboxed sibling runs.
- **Decision**: Authorized disjoint `target/d39-build/d39-03a-sandbox-retention-appcore` in both `writePaths` and `artifactRoots`. Updated §6 verification commands to pin `NOKO_SCCACHE=0`, `CARGO_TARGET_DIR="$PWD/target/d39-build/d39-03a-sandbox-retention-appcore"`, and `CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-03a-sandbox-retention-appcore/build"` so 100% of Cargo outputs land strictly inside this plan's authorized artifact root without touching shared `target/` or invoking `sccache`.

## Progress Log

- 2026-12-12: Implemented typed sandbox container overrides and propagated them through adapter, GraphQL, and server callers; replaced editable workflow filesystem storage with an in-memory adapter. Focused app-core tests passed (13 tests) and five-crate fmt passed. Four-crate nextest is blocked by an include! of apple_container_admission.rs in the unauthorized crates/services/noko-sandbox/src/container_run/apple/launch_drift_tests.rs; its required inner forbid attribute is invalid in that expansion. Authorize the drift-test file and repair the inclusion before rerunning nextest and clippy. Completion criteria remain open.
