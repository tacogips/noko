# Muse ACP App-Core Vendor Selection and TUI Delegator Harness Plan

**Plan ID**: `muse-02-app-tui-enums`
**Status**: In Progress
**Design Reference**: `design-docs/specs/design-muse-acp-and-unified-usage.md` (§2.3)
**Created**: 2026-12-13
**Last Updated**: 2026-12-13

## Related Plans
- **Parallel Sibling (Wave 1)**: `impl-plans/active/muse-01-workflow-catalog-enums.md`
- **Consumer (Wave 5)**: `impl-plans/active/muse-06-composition-wiring.md`
- **Depends On**: None

## Intent and Context
Add `SelectedVendor::MuseAcp` in `noko-app-core` (for vendor discovery/selection) and `HarnessId::Muse` in `noko-tui` (for ACP delegator handoff registration used by `src/composition/serve/acp_registry.rs`). Neither crate depends on `noko-workflow`, `noko-modelcatalog`, or `noko-ai-agents`, so this plan runs in Wave 1 with zero dependency overlap.

### Explicit Non-Goals
- Do NOT touch `noko-workflow`, `noko-modelcatalog`, `noko-ai-agents`, `src/composition`, or TUI chart/UI views.
- Do NOT add `std::env` calls or modify `Cargo.toml`, `Cargo.lock`, `.gitleaks.toml`, or `testdata/audit/signoff.toml`.

## Modules and Pinned Contracts

### 1. App-Core Vendor Selection (`noko-app-core`)

#### `crates/app/noko-app-core/src/vendor_select.rs`
**Status**: Implemented; verified
Imitate `SelectedVendor::OpenCodeAcp` and `KiroAcp` in `crates/app/noko-app-core/src/vendor_select.rs:3-45`.
```rust
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SelectedVendor {
    Codex,
    Claude,
    CursorAcp,
    KiroAcp,
    OpenCodeAcp,
    MuseAcp,
    PiRpc,
}
```
- `named(name)`: map `"muse" | "muse-acp" => Some(SelectedVendor::MuseAcp)`.
- `auto_select`: include `"muse"` in the executable probe list alongside `"kiro-cli"`, `"opencode"`, `"pi"` (after existing entries to preserve existing precedence order when multiple binaries exist).

#### `crates/app/noko-app-core/tests/vendor_profiles.rs`
**Status**: Implemented; verified
Imitate the `OpenCodeAcp` test cases in `crates/app/noko-app-core/tests/vendor_profiles.rs:135-156`.

### 2. TUI Delegator Harness Enum (`noko-tui`)

#### `crates/tui/noko-tui/src/delegator.rs`
**Status**: Implemented; verified
Imitate `HarnessId::Kiro` / `OpenCode` in `crates/tui/noko-tui/src/delegator.rs:10-18`.
```rust
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum HarnessId {
    ClaudeCode,
    Codex,
    Gemini,
    Cursor,
    OpenCode,
    Kiro,
    Muse,
}
```

#### `crates/tui/noko-tui/src/delegator/tests.rs`
**Status**: Implemented; verified
Imitate `crates/tui/noko-tui/src/delegator/tests.rs:59-70`.
- Include `HarnessId::Muse` in the delegator harness handoff list.

## Key Pitfalls and What Not To Do
- **Executable precedence**: Do NOT insert `"muse"` ahead of `"codex"`/`"claude"`/`"cursor-agent"`/`"kiro-cli"`/`"opencode"`/`"pi"` in `auto_select`, or existing precedence tests in `vendor_profiles.rs` may change behavior.
- **No `std::env`**: `auto_select` takes `path_dirs: &[PathBuf]` and `env: &BTreeMap<String, String>` explicitly; never read ambient `PATH`.
- **Line limits**: Keep all touched `.rs` files strictly `< 1000` lines.

## Test Matrix
- `noko-app-core`:
  - `auto_select(&[], &env, Some("muse"))` and `Some("muse-acp")` -> `Some(SelectedVendor::MuseAcp)`.
  - Executable `"muse"` present in `path_dirs` with no higher-priority binary -> `Some(SelectedVendor::MuseAcp)`.
- `noko-tui`:
  - Delegator handoff switching to/from `HarnessId::Muse` preserves monotonic `SandboxCaps` and single-writer turn fence.

## Module Status

| Module | File Path | Status | Tests |
|---|---|---|---|
| Vendor select | `crates/app/noko-app-core/src/vendor_select.rs` | Implemented; verified | integration |
| Vendor profile tests | `crates/app/noko-app-core/tests/vendor_profiles.rs` | Implemented; verified | integration |
| TUI HarnessId | `crates/tui/noko-tui/src/delegator.rs` | Implemented; verified | unit |
| TUI delegator tests | `crates/tui/noko-tui/src/delegator/tests.rs` | Implemented; verified | unit |

## Verification Commands
```bash
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-02-app-tui-enums" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-02-app-tui-enums/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-app-core --test vendor_profiles
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-02-app-tui-enums" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-02-app-tui-enums/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-tui --lib -E 'test(delegator)'
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-02-app-tui-enums" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-02-app-tui-enums/build" mise exec -- cargo clippy -p noko-app-core -p noko-tui --all-targets -- -D warnings
CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko-app-core -p noko-tui -- --check
```
Expected evidence: all four commands exit `0`, `vendor_profiles` and `delegator` tests pass, zero clippy warnings, zero fmt diffs.

## Completion Criteria
- [x] `SelectedVendor::MuseAcp` added and tested in `noko-app-core`
- [x] `HarnessId::Muse` added and tested in `noko-tui`
- [x] All touched `.rs` files remain strictly `< 1000` lines with zero `unsafe` and zero `std::env`
- [x] All verification commands pass with exit code `0`

## Progress Log
- Implemented Muse aliases, non-preempting executable discovery, and TUI harness handoffs with scoped tests. Verification passed: vendor profiles 10/10, delegator 8/8, clippy and format checks exit 0. Results are from the shared working tree; formal reviews and workflow finalization remain downstream.
