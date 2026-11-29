# noko CLI + D20 Official Plugins — Session Handover

**Updated**: 2026-11-29 (JST)  
**Repository**: `/Users/taco/gits/tacogips/noko`  
**`main` HEAD**: `0b4c757` (`1,005 / 1,005` nextest tests passing across `200` binaries; `cargo fmt -- --check` and `cargo clippy --workspace --all-targets -- -D warnings` passing; `0` Rust files `>= 1,000` lines)  
**Milestone Boundary**: Complete `noko` CLI + D20 Official Plugins (Phases 0–7) + end-to-end CLI review & iterative improvement loop. **STOP before Phase 8 GPUI Desktop Dashboard (`noko-app`).**

---

## 1. Completed & Merged on `main` (6 / 11 Implementation Waves)

| Wave | Scope | Merge Commit | Status |
|---|---|---|---|
| Stage 1 | 15 design docs, 46 impl plans, 64 Lean 4 files (858 theorems, 0 `sorry`, `-DwarningAsError=true`) | `0164451` (pushed) | Done |
| `IMPL-00A` | Root workspace + 8 foundation crates (`buildinfo`, `clock`, `redact`, `fsafe`, `flock`, `httpx`, `retry`, `archtest`) | `8f7fab7` | Merged & cleaned |
| `IMPL-00B` | 10 foundation crates (`sqlitex`, `procrun`, `kinko`, `cron`, `routine`, `cliargs`, `jsengine`, `regexpx`, `release-units`, `units.toml`) | `190c4d5` | Merged & cleaned |
| `IMPL-01` | Phase 1 SDK (`noko-acp`, `noko-tool-kit`, `noko-oauth`, `noko-google-auth`) + macOS/Linux ACL helpers | `dac9723` | Merged & cleaned |
| `IMPL-03A` | 10 Google & Productivity D20 official plugins (`noko-plugin.toml`) + 36 standalone `bins/noko-*` CLIs | `468f464` | Merged & cleaned |
| `IMPL-04A` | Phase 4A Core (`noko-workflow`, `noko-memory`, `noko-session`, `noko-store-sqlite`, `noko-loop`) | `8ea04bb` | Merged & cleaned |
| D22 | Workflow Node Container Selection & Registered Environment Default Container (`decisions.md`, `p6-sandbox-publicweb.md`, `p7-cli-noko-root.md`) | `e10aeb7` | Recorded on `main` |
| `IMPL-02` | Phase 2 AI Agents runtime (exact 9 vendors in `AgentDriverPolicy.lean`, CodexDriver, usage, dispatch) + `bins/noko-ai-agents` | `0b4c757` | Merged & cleaned |

---

## 2. Paused & Cleanly Checkpointed Waves (Resume After Quota Reset)

Both paused waves have **zero uncommitted changes**, **zero files `>= 1,000` lines**, and **passed the Git Email Privacy Gate**.

### 2.1 `IMPL-03B` — Social, Web, Webhooky, S3, Anydoc Official Plugins + Apple macOS CLI
- **Worktree**: `/Users/taco/gits/tacogips/noko-impl-03b`
- **Branch / HEAD**: `impl/p3b-plugins-social-web-apple` @ `d0ae185`
- **Session Store**: `/Users/taco/.riela/sessions-noko-impl-03b`
- **Verified**: Full-workspace `cargo fmt -- --check`, `cargo clippy --workspace --all-targets -- -D warnings`, and `cargo nextest run --workspace --locked` **all pass**.
- **Completed (9 / 11 plugins + 20 bin scaffolds)**: `anydoc`, `instagram`, `meta-marketing`, `resend`, `thread`, `tiktok-business`, `web`, `webhooky`, `x` (321 files, +37,337 lines).
- **Remaining**:
  1. `crates/plugins/s3` (`p3b-11-plugin-s3.md`, currently 13-line scaffold) + `bins/noko-s3`
  2. `crates/plugins/apple` (`p3b-13-apple-macos.md`, currently 503 LOC WIP, D16 standalone macOS CLI only — NOT a workflow plugin, clean non-macOS stubs) + `bins/noko-apple`, `bins/noko-apple-reader`
- **Resume Action**: Launch a focused `IMPL-03B-CONT` `riela` run in `/Users/taco/gits/tacogips/noko-impl-03b` scoped strictly to `s3` and `apple` (plus wiring their standalone `bins/`). Merge into `main`, then immediately delete `noko-impl-03b/target` and remove the worktree.

### 2.2 `IMPL-04B` — Runner (+ D18 Stall Watchdog), Distributed, Specialist, Observe, Surface
- **Worktree**: `/Users/taco/gits/tacogips/noko-impl-04b`
- **Branch / HEAD**: `impl/p4b-runner-watchdog-distributed-specialist` @ `9fc83db`
- **Session Store**: `/Users/taco/.riela/sessions-noko-impl-04b`
- **Verified**: Full-workspace `cargo fmt -- --check`, `cargo clippy --workspace --all-targets -- -D warnings`, and `cargo nextest run --workspace --locked` (**899 / 899 passed in 5.92s**) **all pass**.
- **Completed (3 / 5 crates + Phase 4B session/SQLite contracts)**: `noko-distributed` (6,035 LOC), `noko-observe` (570 LOC), `noko-surface` (986 LOC), plus `noko-session`/`noko-store-sqlite`/`noko-archtest` upgrades (including macOS `/tmp` canonicalization fix in `staged.rs`).
- **Remaining**:
  1. `crates/core/noko-runner` (`p4-runner-core.md`, `p4-node-stall-recovery.md` D18 Stall Watchdog, `p4-runner-nested-fanout.md`; SQLite-free library deps)
  2. `crates/core/noko-specialist` (`p4-specialist-surface-observe.md`)
- **Resume Action**: Launch a focused `IMPL-04B-CONT` `riela` run in `/Users/taco/gits/tacogips/noko-impl-04b` scoped strictly to `noko-runner` and `noko-specialist`. Merge into `main`, then immediately delete `noko-impl-04b/target` and remove the worktree.

---

## 3. Queued Waves (Launch After Dependencies Merge)

0. **Workspace Hygiene Pass (Option A — immediately after `IMPL-03B` and `IMPL-04B` merge, before `IMPL-05`)**:
   - Narrow `default-members` in root `Cargo.toml` to core/CLI crates (`foundation`, `sdk`, `ai-agents`, `core`, `services`, `tooling`, core `bins/noko*`) while keeping all official plugins in `members` for `--workspace` and release builds.
   - Wire `cargo-hakari` (`crates/foundation/noko-workspace-hack` or allowlisted in `noko-archtest`) + `.config/hakari.toml` for the benchmarked `-43%` cross-crate `cargo check` speedup (`38.74s -> 22.03s`).
   - Verify `cargo fmt -- --check`, `cargo clippy --workspace --all-targets -- -D warnings`, `cargo nextest run --workspace --locked`, and `noko-archtest`.

1. **`IMPL-05`** (`impl/p5-work-dirtxn-retention-pkg-registry`, depends on `IMPL-04B`):
   - Plans: `p5-work-runtime.md`, `p5-dirtxn-retention.md`, `p5-pkg-registry.md` (`noko-work`, `noko-dirtxn`, `noko-retention`, `noko-pkg`, `noko-registry`).
2. **`IMPL-06`** (`impl/p6-server-sandbox-publicweb-pluginhost`, depends on `IMPL-04B`, `IMPL-05`):
   - Plans: `p6-server-http-graphql.md`, `p6-sandbox-publicweb.md`, `p6-plugin-host-catalog.md`.
   - **Must include D22**: `Runtime::Default` in `noko-workflow` + `ContainerSelection::{Default, Concrete(ContainerTarget)}` and per-environment `ContainerRegistry` (`~/.noko/nokoapp/containers.toml` + `NOKO_DEFAULT_CONTAINER_{RUNTIME,IMAGE,PROFILE}`) in `noko-sandbox`.
3. **`IMPL-07`** (`impl/p7-cli-noko-root`, depends on `IMPL-03B`, `IMPL-06`):
   - Plans: `p7-cli-noko-root.md`, `p7-bots-pairing.md`, `p7-ask-routing.md`.
   - **Must include D22**: `noko sandbox container {list,register,remove,default,show}` CLI subcommands.
4. **End-to-End CLI Smoke Tests & Adversarial Review Loop** (after `IMPL-07` merges):
   - Build and smoke-test real `noko` CLI and official `noko-*` plugin binaries.
   - Run a final `riela` adversarial review & improvement pass across the entire CLI + plugin workspace (also cleaning up any remaining `unused_dependencies` warnings).
   - Verify `cargo fmt -- --check`, `cargo clippy --workspace --all-targets -- -D warnings`, `cargo nextest run --workspace --locked`, `noko-archtest`, `cd formal && lake build`, Privacy Gate, and `0` leftover worktrees.
   - **STOP before Phase 8 GPUI Desktop Dashboard (`noko-app`).**

---

## 4. Shared Environment & Hygiene Reminders

Always export these in every worktree command and `riela` launch:
```bash
export CARGO_TERM_QUIET=true
export CARGO_HOME="/Users/taco/gits/tacogips/noko/.mise/cache/cargo"
export SCCACHE_DIR="/Users/taco/gits/tacogips/noko/.mise/cache/sccache"
export RUSTC_WRAPPER="sccache"
```
- Always declare `artifactRoots: ['target', '.mise/cache']` in `riela` prompts.
- Immediately after merging any worktree into `main`, delete `<worktree>/target` and remove `<worktree>` (`rm -rf <wt>/target && git worktree remove <wt> && rm -rf <wt>`).
- Run the Git Email Privacy Gate before every commit/tag/push; never push unless requested.
