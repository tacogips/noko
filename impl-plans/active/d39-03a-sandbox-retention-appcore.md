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
  - `crates/services/noko-adapter/tests/native_apple_container.rs`
  - `crates/services/noko-adapter/tests/d22_engine_acceptance.rs`
  - `crates/services/noko-server/src/builtin_execution/media/config.rs`
  - `crates/services/noko-server/src/builtin_execution/media/container.rs`
  - `crates/services/noko-server/src/builtin_execution/media/mod.rs`
  - `crates/services/noko-server/src/builtin_execution/media/tool_probe.rs`
  - `crates/services/noko-server/src/builtin_execution/command_tests/media_container_fixture.rs`
  - `crates/services/noko-server/src/workflow_ops/private_workflow/launcher.rs`
  - `crates/services/noko-server/tests/phase6_domains_http/inline_builtin/container_test/native.rs`
  - `crates/services/noko-server/tests/phase6_domains_http/inline_builtin/container_test/native/interruption.rs`
  - `crates/services/noko-server/tests/support/container_media_tools.rs`
  - `crates/app/noko-app-core/src/paths.rs`
  - `crates/app/noko-app-core/src/editor.rs`
- **Shared Paths**: `[]`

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
   - Propagate `overrides: &DefaultContainerOverrides` (instead of `&EnvMap`) into `ContainerRegistry::resolve_workflow_sandbox` / `resolve_workflow_execution` (`native_binding.rs:151,193`) and update `native/tests.rs`, `native/tests/{binding_tests.rs,broker_tests.rs}`, `tests/native_apple_container.rs`, and `tests/d22_engine_acceptance.rs`.
3. `crates/services/noko-server/`:
   - Propagate `overrides: &DefaultContainerOverrides` through `src/builtin_execution/media/{config.rs,container.rs,mod.rs,tool_probe.rs}`, `src/builtin_execution/command_tests/media_container_fixture.rs`, `src/workflow_ops/private_workflow/launcher.rs`, `tests/phase6_domains_http/inline_builtin/container_test/native.rs`, `tests/phase6_domains_http/inline_builtin/container_test/native/interruption.rs`, and `tests/support/container_media_tools.rs`.
4. `crates/app/noko-app-core/src/{paths.rs,editor.rs}`:
   - Remove `self.app_root.join("workflows/editable")` and `self.app_root.join("workflows")` from `HostPaths::ensure_layout` in `paths.rs`.
   - Remove filesystem `workflows/editable` path assumptions in `editor.rs` in favor of DB-backed workflow identifiers/callbacks.

## 4. Key Pitfalls & What Not To Do

- **Near-1000-line file cap (`F-D39-PLAN-07`)**: `crates/services/noko-sandbox/tests/apple_container_admission.rs` is already `997` lines (only `3` lines under the `1000`-line limit!). Keep edits to `apple_container_admission.rs` strictly line-neutral or shorter (replacing `EnvMap` inserts with `&DefaultContainerOverrides` inline) so it remains strictly `< 1000` lines without requiring a new file!
- Preserve exact fail-closed validation behavior for `DefaultContainerOverrides` (empty string `""` or invalid runtime name fails closed, matching `Services.ContainerSelection` theorems).
- Verify ZERO remaining callers of `ContainerRegistry::resolve*` or `resolve_workflow_*` in `noko-sandbox`, `noko-adapter`, or `noko-server` still pass `&EnvMap`.

## 5. Test Cases

- `ContainerRegistry::resolve` with `DefaultContainerOverrides { profile: Some("missing"), .. }` -> `Err` (unknown profile denied).
- `ContainerRegistry::resolve` with `DefaultContainerOverrides { profile: Some("p"), runtime: Some("podman"), .. }` when profile `p` uses `docker` -> `Err` (conflicting runtime denied).
- `ContainerRegistry::resolve` with concrete target ignores invalid `DefaultContainerOverrides`.
- `noko-adapter` binding/broker tests and `noko-server` media container / launcher tests compile and pass with `DefaultContainerOverrides`.
- `HostPaths::ensure_layout` creates `operator`, `plugin`, `logs`, `profiles`, `containers` and does NOT create `workflows/editable`.

## 6. Verification Commands

- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-sandbox -p noko-adapter -p noko-app-core -E 'test(container) | test(registry) | test(binding) | test(broker) | test(paths) | test(editor)'` — exit `0`.
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-server -E 'test(media) | test(launcher) | test(container_test)'` — exit `0`.
- `CARGO_TERM_QUIET=true mise exec -- cargo clippy -p noko-sandbox -p noko-adapter -p noko-server -p noko-app-core --all-targets -- -D warnings` — exit `0`.
- `mise exec -- cargo fmt -p noko-sandbox -p noko-adapter -p noko-server -p noko-app-core -- --check` — exit `0`.

## 7. Completion Criteria

- [ ] Zero `NOKO_DEFAULT_CONTAINER_{PROFILE,RUNTIME,IMAGE}` reads remain in `noko-sandbox`, `noko-adapter`, or `noko-server`.
- [ ] Every caller of `ContainerRegistry::resolve`, `resolve_workflow_sandbox`, `resolve_workflow_execution`, and `resolve_workflow_selection` in those three crates uses `&DefaultContainerOverrides`.
- [ ] `noko-app-core` removes `workflows/editable` assumptions.
- [ ] All touched `.rs` files `< 1000` lines (specifically `apple_container_admission.rs < 1000`); scoped nextest, clippy, and fmt pass across all 4 crates.

## Progress Log

- _Pending Wave 1 execution._
