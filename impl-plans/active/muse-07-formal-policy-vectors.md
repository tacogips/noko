# Formal AgentDriverPolicy Spec, Oracle, Harness, and Vector Refresh Plan

**Plan ID**: `muse-07-formal-policy-vectors`
**Status**: In Progress
**Design Reference**: `design-docs/specs/design-muse-acp-and-unified-usage.md` (§2.3, §3.1, §5.3)
**Created**: 2026-12-13
**Last Updated**: 2026-12-13

## Related Plans
- **Depends On**: `impl-plans/active/muse-05-adapter-and-server.md`
- **Parallel Sibling (Wave 5)**: `impl-plans/active/muse-06-composition-wiring.md`

## Intent and Context
Keep the Lean 4 `NokoSpec.Agents.AgentDriverPolicy` specification, its Oracle handlers/codecs, the Rust `noko-formal-harness` adapter/generator, and the committed `testdata/formal/Agents.AgentDriverPolicy.{jsonl,manifest.json}` replay vectors synchronized with `Vendor::MuseAcp` and the expanded `Vendor::supports_usage()` capability table (`claudeCode`, `codex`, `antigravity`, `gemini`, `kiroAcp`, `museAcp`).

### Explicit Non-Goals
- Do NOT regenerate vectors for any module other than `Agents.AgentDriverPolicy`.
- Do NOT manually edit hashes in `testdata/formal/Agents.AgentDriverPolicy.manifest.json`.
- Do NOT introduce `sorry` or `admit` in Lean 4 specs.
- Do NOT touch `src/composition/*`, `noko-ai-agents`, `.gitleaks.toml`, or `testdata/audit/signoff.toml`.

## Modules and Pinned Contracts

### 1. Lean 4 Formal Spec and Oracle (`formal/`)

#### `formal/NokoSpec/Agents/AgentDriverPolicy.lean`
**Status**: Implemented
Imitate `openCodeAcp` and `piRpc` in `formal/NokoSpec/Agents/AgentDriverPolicy.lean:6-36`.
- Add `museAcp` to `inductive Vendor`, `inductive DriverTarget`, `def dispatch` (`| .museAcp => .museAcp`), and `def isCLI` (`| ... | .museAcp => true`).
- Update `def supportsUsage : Vendor -> Bool` to:
  `| .claudeCode | .codex | .antigravity | .gemini | .kiroAcp | .museAcp => true | _ => false`.
- Keep all existing theorems (`cursor_acp_is_a_separate_cli_driver`, `dispatch_total_and_injective`, `mcp_implies_cli`, etc.) compiling with zero warnings and zero `sorry`/`admit`.

#### `formal/Oracle/Groups/AgentsProtocol/AgentDriverPolicy.lean` and `Codecs/AgentDriverPolicy.lean`
**Status**: Implemented
Imitate `openCodeAcp` / `piRpc` in `formal/Oracle/Groups/AgentsProtocol/AgentDriverPolicy.lean:85-90` and `Codecs/AgentDriverPolicy.lean:20-65`.
- Add `.museAcp` encode/decode codec arms for `Vendor` and `DriverTarget`.
- Include `museAcp` in oracle smoke cases for `dispatch`, `isCLI`, and `supportsUsage` (alongside `kiroAcp`, `antigravity`, `gemini` returning `true` for `supportsUsage`).

### 2. Rust Formal Harness Adapter and Generator (`noko-formal-harness`)

#### `crates/tooling/noko-formal-harness/src/adapters/agents_protocol/agent_driver_policy.rs`
**Status**: Implemented
Imitate `"openCodeAcp" => Vendor::OpenCodeAcp` at line 142.
- Add `"museAcp" => Vendor::MuseAcp` in `vendor(...)`.

#### `crates/tooling/noko-formal-harness/src/gen/agents_protocol/agent_driver_policy.rs`
**Status**: Implemented
Imitate `"openCodeAcp"` at line 10.
- Add `"museAcp"` to `const VENDORS: &[&str]`.

### 3. Scoped Regenerated Replay, Registry, and Manifest Artifacts (`testdata/formal/`)

#### `testdata/formal/Agents.AgentDriverPolicy.jsonl`, `testdata/formal/Agents.AgentDriverPolicy.manifest.json`, `testdata/formal/registry.json`, and `testdata/formal/manifest.sha256.json`
**Status**: Implemented
- Adding `museAcp` and updated `supportsUsage` smoke examples in `formal/Oracle/Groups/AgentsProtocol/AgentDriverPolicy.lean` changes example counts exported by `noko-oracle --registry-json` (`dispatch`, `isCLI`, `supportsUsage`).
- Refresh `testdata/formal/registry.json` via `noko-formal-vectors update-registry --oracle formal/.lake/build/bin/noko-oracle` after `mise run formal:oracle-build`.
- Regenerate ONLY `testdata/formal/Agents.AgentDriverPolicy.jsonl` and its sidecar `testdata/formal/Agents.AgentDriverPolicy.manifest.json` (plus the updated `testdata/formal/manifest.sha256.json` tracking both `registry.json` and the regenerated module artifacts) via `mise run formal:vectors -- --module Agents.AgentDriverPolicy`.

## Key Pitfalls and What Not To Do
- **DO NOT hand-edit JSONL, registry, or manifest hashes**: `verify-manifest`, `manifest_is_current`, and `live_registry_matches_snapshot` compare live oracle metadata and cryptographic digests over the Lean spec, oracle handlers, codecs, generator, and `registry.json`; always regenerate via `formal:oracle-build` -> `update-registry` -> `formal:vectors -- --module Agents.AgentDriverPolicy`.
- **Artifact roots**: Both `formal/.lake` (Lean build cache/oracle binary) and `target/muse-build/muse-07-formal-policy-vectors` (Cargo target dir) are authorized `artifactRoots`; pin `CARGO_TARGET_DIR` and `CARGO_BUILD_BUILD_DIR` inside `target/muse-build/muse-07-formal-policy-vectors` when invoking `mise run formal:vectors` and `cargo`.
- **Scoped module only**: Always pass `--module Agents.AgentDriverPolicy` and `NOKO_FORMAL_MODULES=Agents.AgentDriverPolicy` so unrelated formal modules stay untouched.

## Test Matrix
- Scoped `Agents.AgentDriverPolicy` vectors assert:
  - `dispatch(.museAcp) == .museAcp`, `isCLI(.museAcp) == true`, `supportsMCP(.museAcp) == false`, `supportsModels(.museAcp) == false`, `supportsTranscription(.museAcp) == false`.
  - `supportsUsage` == `true` for `claudeCode`, `codex`, `antigravity`, `gemini`, `kiroAcp`, `museAcp`, and `false` for `cursor`, `cursorAcp`, `openCodeAcp`, `piRpc`, `cursorApi`, `openai`, `anthropic`, `openrouter`.
- `verify-manifest`, `manifest_is_current`, and `NOKO_FORMAL_ORACLE=1 --test registry_snapshot` (`live_registry_matches_snapshot`) pass with zero stale hashes or example-count mismatches.

## Module Status

| Module | File Path | Status | Tests |
|---|---|---|---|
| Lean AgentDriverPolicy spec | `formal/NokoSpec/Agents/AgentDriverPolicy.lean` | Implemented | `formal:oracle-build` |
| Lean Oracle handler & codecs | `formal/Oracle/Groups/AgentsProtocol/{AgentDriverPolicy,Codecs/AgentDriverPolicy}.lean` | Implemented | `registry_snapshot` |
| Harness adapter | `crates/tooling/noko-formal-harness/src/adapters/agents_protocol/agent_driver_policy.rs` | Implemented | `replay_available_vectors` |
| Harness generator | `crates/tooling/noko-formal-harness/src/gen/agents_protocol/agent_driver_policy.rs` | Implemented | `manifest_is_current` |
| Scoped vectors & sidecar | `testdata/formal/Agents.AgentDriverPolicy.{jsonl,manifest.json}` | Implemented | `verify-manifest` |
| Registry & root manifest | `testdata/formal/{registry.json,manifest.sha256.json}` | Implemented | `registry_snapshot`, `verify-manifest` |

## Verification Commands
```bash
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-07-formal-policy-vectors" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-07-formal-policy-vectors/build" mise run formal:oracle-build
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-07-formal-policy-vectors" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-07-formal-policy-vectors/build" mise exec -- cargo run --locked --offline -p noko-formal-harness --bin noko-formal-vectors -- update-registry --oracle formal/.lake/build/bin/noko-oracle
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-07-formal-policy-vectors" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-07-formal-policy-vectors/build" mise run formal:vectors -- --module Agents.AgentDriverPolicy
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-07-formal-policy-vectors" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-07-formal-policy-vectors/build" mise exec -- cargo run --locked --offline -p noko-formal-harness --bin noko-formal-vectors -- verify-manifest
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-07-formal-policy-vectors" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-07-formal-policy-vectors/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 NOKO_FORMAL_MODULES=Agents.AgentDriverPolicy mise exec -- cargo nextest run --locked --offline -p noko-formal-harness -E 'test(replay_available_vectors) or test(manifest_is_current)'
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-07-formal-policy-vectors" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-07-formal-policy-vectors/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 NOKO_FORMAL_ORACLE=1 mise exec -- cargo nextest run --locked --offline -p noko-formal-harness --test registry_snapshot
CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko-formal-harness -- --check
```
Expected evidence: all seven commands exit `0`; oracle builds cleanly with zero warnings/sorry; `testdata/formal/registry.json`, `testdata/formal/Agents.AgentDriverPolicy.{jsonl,manifest.json}`, and `testdata/formal/manifest.sha256.json` reflect `museAcp` and updated `supportsUsage`; `verify-manifest`, `replay_available_vectors`, `manifest_is_current`, and `live_registry_matches_snapshot` pass.

## Completion Criteria
- [x] `formal/NokoSpec/Agents/AgentDriverPolicy.lean` and Oracle handler/codecs updated with `museAcp` and updated `supportsUsage`
- [x] `noko-formal-harness` adapter and generator updated with `"museAcp"`
- [x] `testdata/formal/registry.json` refreshed via `update-registry` from the rebuilt Lean oracle
- [x] `testdata/formal/Agents.AgentDriverPolicy.{jsonl,manifest.json}` and `testdata/formal/manifest.sha256.json` refreshed via `mise run formal:vectors -- --module Agents.AgentDriverPolicy`
- [x] `verify-manifest`, `replay_available_vectors`, `manifest_is_current`, `NOKO_FORMAL_ORACLE=1 --test registry_snapshot`, and `cargo fmt` exit `0`

## Progress Log
- 2026-12-13: Implemented Muse ACP formal policy, codecs, smoke cases, and harness vendor domain; refreshed the registry and scoped vectors. All seven plan verification gates passed; replay/manifest: 2 tests, live registry: 3 tests. Crate-scoped Clippy also passed. Logs: `tmp/muse-acp-and-unified-usage/muse-07-formal-policy-vectors/gate-{1..8}.log`. Independent review and workflow finalization remain pending.
