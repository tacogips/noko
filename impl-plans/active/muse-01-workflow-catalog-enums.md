# Muse ACP Upstream Workflow, Model Catalog, and Orchestrator Enums Plan

**Plan ID**: `muse-01-workflow-catalog-enums`
**Status**: In Progress
**Design Reference**: `design-docs/specs/design-muse-acp-and-unified-usage.md` (§2.1, §2.3)
**Created**: 2026-12-13
**Last Updated**: 2026-12-13

## Related Plans
- **Parallel Sibling (Wave 1)**: `impl-plans/active/muse-02-app-tui-enums.md`
- **Next (Wave 2)**: `impl-plans/active/muse-03-aiagents-muse-acp.md`
- **Depends On**: None

## Intent and Context
Add the upstream `MuseAcp` backend enum variants to `noko-workflow`, `noko-modelcatalog`, and `noko-orchestrator` so `noko-ai-agents`, `noko-adapter`, `noko-server`, and `src/composition` can wire `Vendor::MuseAcp` (`"muse-acp"`) without missing upstream enum variants. These three crates have no dependency on `noko-ai-agents`, `noko-app-core`, or `noko-tui`.

### Explicit Non-Goals
- Do NOT modify `noko-ai-agents`, `noko-adapter`, `noko-server`, `noko-plugin`, `noko-parity`, `src/composition`, or `formal/`.
- Do NOT modify `Cargo.toml`, `Cargo.lock`, `.gitleaks.toml`, or `testdata/audit/signoff.toml`.
- Do NOT introduce new dependencies or refactor unrelated backends.

## Modules and Pinned Contracts

### 1. Workflow Backend Enum and Validation (`noko-workflow`)

#### `crates/core/noko-workflow/src/instance.rs`
**Status**: IMPLEMENTED
Imitate `Backend::KiroAcpAgent` and `Backend::OpenCodeAcpAgent` in `crates/core/noko-workflow/src/instance.rs:12-45`.
```rust
pub enum Backend {
    // ... existing variants ...
    #[serde(alias = "museAcpAgent")]
    MuseAcpAgent,
}
```
- `#[serde(rename_all = "kebab-case")]` serializes `Backend::MuseAcpAgent` as `"muse-acp-agent"` and accepts `"museAcpAgent"` via `alias`.
- Include `Self::MuseAcpAgent` in `Backend::cli(&self)`.

#### `crates/core/noko-workflow/src/model/backend_policy.rs`
**Status**: IMPLEMENTED
Imitate `serialize_models` in `crates/core/noko-workflow/src/model/backend_policy.rs:19-43`.
- Add canonical sort key `Backend::MuseAcpAgent => "muse-acp-agent"`.

#### `crates/core/noko-workflow/src/validate/payload_semantics.rs`
**Status**: IMPLEMENTED
Imitate `supports_tool_preset` in `crates/core/noko-workflow/src/validate/payload_semantics.rs:8-20`.
- Group `Backend::MuseAcpAgent` with `Backend::CursorCliAgent | Backend::KiroAcpAgent | Backend::OpenCodeAcpAgent => *preset == ToolPreset::ShellReadonly`.

### 2. Model Catalog Backend and Built-in Manifest (`noko-modelcatalog`)

#### `crates/services/noko-modelcatalog/src/backend.rs`
**Status**: IMPLEMENTED
Imitate `ExecutionBackend::KiroAcp` / `OpenCodeAcp` in `crates/services/noko-modelcatalog/src/backend.rs:5-61`.
```rust
pub enum ExecutionBackend {
    // ... existing variants ...
    MuseAcp,
}
impl ExecutionBackend {
    pub const ALL: [Self; 13] = [ /* existing 12 + Self::MuseAcp */ ];
    pub const fn acp_default_model(self) -> Option<&'static str>; // MuseAcp => Some("muse")
    pub const fn id(self) -> &'static str;                        // MuseAcp => "muse-acp"
}
```

#### `crates/services/noko-modelcatalog/src/manifest.rs`
**Status**: IMPLEMENTED
Imitate `KiroAcp`/`OpenCodeAcp` in `crates/services/noko-modelcatalog/src/manifest.rs:8-23,100-104`.
- Add `(B::MuseAcp, B::MuseAcp.acp_default_model().unwrap())` to `manifest_models()`.
- Add `(B::MuseAcp, ProviderKind::AcpAgent { launcher: None })` to `builtin_providers()`.

#### `crates/services/noko-modelcatalog/src/instance.rs`
**Status**: IMPLEMENTED
Imitate `crates/services/noko-modelcatalog/src/instance.rs:122-127`.
- Admit `ExecutionBackend::MuseAcp` under `ProviderKind::AcpAgent { .. }`.

#### `crates/services/noko-modelcatalog/tests/instance_validation.rs`
**Status**: IMPLEMENTED
Imitate the `KiroAcp` / `OpenCodeAcp` assertions in `crates/services/noko-modelcatalog/tests/instance_validation.rs:107-145,206-226`.

### 3. Orchestrator Archetype Dispatch (`noko-orchestrator`)

#### `crates/services/noko-orchestrator/src/send.rs`
**Status**: IMPLEMENTED
Imitate `crates/services/noko-orchestrator/src/send.rs:354-364`.
- Map `"muse-acp" => Backend::MuseAcpAgent`.

#### `crates/services/noko-orchestrator/tests/archetypes.rs`
**Status**: IMPLEMENTED
Imitate `crates/services/noko-orchestrator/tests/archetypes.rs:155-162`.
- Include `Backend::MuseAcpAgent` in the archetype backend binding test matrix.

## Key Pitfalls and What Not To Do
- **Reserved provider ID**: `ProviderId::parse("muse-acp")` MUST fail automatically because `instance.rs:20` rejects any ID matching `ExecutionBackend::ALL.iter().any(|b| b.id() == value)`. Verify this in `instance_validation.rs`.
- **Canonical serde name**: `Backend::MuseAcpAgent` must serialize as `"muse-acp-agent"`, not `"museAcpAgent"` (alias is deserialize-only).
- **Tool preset**: `MuseAcpAgent` supports `ToolPreset::ShellReadonly` ONLY; `ToolPreset::None` and `ToolPreset::WebSearch` MUST be rejected.
- **Line limits & safety**: Keep every touched `.rs` file `< 1000` lines, zero `unsafe`, zero `std::env` calls.

## Test Matrix
- `noko-workflow`:
  - `executionBackend: "muse-acp-agent"` and `"museAcpAgent"` -> deserialize to `Backend::MuseAcpAgent`, serialize to `"muse-acp-agent"`.
  - `agentToolPolicy.preset == "shell-readonly"` with `muse-acp-agent` -> valid; `"none"` / `"web-search"` -> `invalidToolPolicy`.
  - `BackendPolicy` `modelByBackend` containing `muse-acp-agent` -> sorted lexically by canonical wire name.
- `noko-modelcatalog`:
  - `ExecutionBackend::MuseAcp.id() == "muse-acp"`, `serde_json::to_string == "\"muse-acp\""`, `acp_default_model() == Some("muse")`.
  - `ProviderId::parse("muse-acp")` -> `Err`.
  - `manifest_models()` includes `(MuseAcp, "muse")`; `builtin_providers()` includes `(MuseAcp, ProviderKind::AcpAgent { launcher: None })`; `ProviderInstance::validate()` accepts `MuseAcp` with `ProviderKind::AcpAgent` and rejects `CliAgent`/`ApiKey`.
- `noko-orchestrator`:
  - `Archetypes::load().bind(..., Backend::MuseAcpAgent, ...)` succeeds and `send.rs` maps `"muse-acp"` to `Backend::MuseAcpAgent`.

## Module Status

| Module | File Path | Status | Tests |
|---|---|---|---|
| Workflow Backend enum | `crates/core/noko-workflow/src/instance.rs` | IMPLEMENTED | unit |
| Workflow BackendPolicy | `crates/core/noko-workflow/src/model/backend_policy.rs` | IMPLEMENTED | unit |
| Workflow payload semantics | `crates/core/noko-workflow/src/validate/payload_semantics.rs` | IMPLEMENTED | unit |
| Modelcatalog backend | `crates/services/noko-modelcatalog/src/backend.rs` | IMPLEMENTED | integration |
| Modelcatalog manifest | `crates/services/noko-modelcatalog/src/manifest.rs` | IMPLEMENTED | integration |
| Modelcatalog instance | `crates/services/noko-modelcatalog/src/instance.rs` | IMPLEMENTED | integration |
| Modelcatalog tests | `crates/services/noko-modelcatalog/tests/instance_validation.rs` | IMPLEMENTED | integration |
| Orchestrator send mapping | `crates/services/noko-orchestrator/src/send.rs` | IMPLEMENTED | integration |
| Orchestrator tests | `crates/services/noko-orchestrator/tests/archetypes.rs` | IMPLEMENTED | integration |

## Verification Commands
Run all commands with per-plan isolated target dir:
```bash
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-01-workflow-catalog-enums" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-01-workflow-catalog-enums/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-workflow --lib -E 'test(backend_policy) or test(preset_must_have_compatible_backend) or test(layered_patches)'
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-01-workflow-catalog-enums" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-01-workflow-catalog-enums/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-modelcatalog --test instance_validation
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-01-workflow-catalog-enums" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-01-workflow-catalog-enums/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-orchestrator --test archetypes
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-01-workflow-catalog-enums" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-01-workflow-catalog-enums/build" mise exec -- cargo clippy -p noko-workflow -p noko-modelcatalog -p noko-orchestrator --all-targets -- -D warnings
CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko-workflow -p noko-modelcatalog -p noko-orchestrator -- --check
```
Expected evidence: all five commands exit `0` with non-zero executed test counts in `noko-workflow` (`backend_policy`, `preset_must_have_compatible_backend`, `layered_patches`), `noko-modelcatalog::instance_validation`, and `noko-orchestrator::archetypes` (including `web_research_rejects_cursor_binding`), zero clippy warnings, and zero fmt diffs.

## Completion Criteria
- [x] `Backend::MuseAcpAgent` added and serialized/validated in `noko-workflow`
- [x] `ExecutionBackend::MuseAcp` (`"muse-acp"`, placeholder `"muse"`) added to `noko-modelcatalog` and tested
- [x] `"muse-acp" => Backend::MuseAcpAgent` wired and tested in `noko-orchestrator`
- [x] All touched `.rs` files remain strictly `< 1000` lines with zero `unsafe` and zero `std::env`
- [x] All verification commands pass with exit code `0`

## Progress Log
- 2026-12-13: Implemented workflow, catalog, and orchestrator enum wiring and regression tests. Required scoped verification passed: workflow 5, model catalog 12, archetypes 13, dispatch 1; clippy and fmt passed. Formal review and finalization are downstream.
