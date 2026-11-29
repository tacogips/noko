# noko CLI + D20 Official Plugins — Session Handover

**Updated**: 2026-11-29 17:38 (JST)  
**Repository**: `/Users/taco/gits/tacogips/noko`  
**`main` HEAD**: `2c9f8c4` (full workspace: `1,540 / 1,540` nextest tests passing across `361` binaries; Option A active: narrowed `default-members` + `cargo-hakari` `noko-workspace-hack`, `noko-archtest` `23/23`, default `nextest` `950/950`; `0` Rust files `>= 1,000` lines)  
**Milestone Boundary**: Complete `noko` CLI + D20 Official Plugins (Phases 0–7) + end-to-end CLI review & iterative improvement loop. **STOP before Phase 8 GPUI Desktop Dashboard (`noko-app`).**

---

## 1. Completed & Merged on `main` (8 / 11 Implementation Waves)

| Wave | Scope | Commit | Status |
|---|---|---|---|
| Stage 1 | 15 design docs, 46 impl plans, 64 Lean 4 files (858 theorems, 0 `sorry`, `-DwarningAsError=true`) | `0164451` (pushed) | Done |
| `IMPL-00A` | Root workspace + 8 foundation crates (`buildinfo`, `clock`, `redact`, `fsafe`, `flock`, `httpx`, `retry`, `archtest`) | `8f7fab7` | Merged & cleaned |
| `IMPL-00B` | 10 foundation crates (`sqlitex`, `procrun`, `kinko`, `cron`, `routine`, `cliargs`, `jsengine`, `regexpx`, `release-units`, `units.toml`) | `190c4d5` | Merged & cleaned |
| `IMPL-01` | Phase 1 SDK (`noko-acp`, `noko-tool-kit`, `noko-oauth`, `noko-google-auth`) + macOS/Linux ACL helpers | `dac9723` | Merged & cleaned |
| `IMPL-02` | Phase 2 AI Agents runtime (exact 9 vendors in `AgentDriverPolicy.lean`, CodexDriver, usage, dispatch) + `bins/noko-ai-agents` | `0b4c757` | Merged & cleaned |
| `IMPL-03A` | 10 Google & Productivity D20 official plugins (`noko-plugin.toml`) + 36 standalone `bins/noko-*` CLIs | `468f464` | Merged & cleaned |
| `IMPL-03B` | 10 Social/Web/Webhooky/S3/Anydoc D20 official plugins + standalone Apple CLI (`1,540/1,540` workspace tests) | `afab275` | Merged & cleaned |
| `IMPL-04A` | Phase 4A Core (`noko-workflow`, `noko-memory`, `noko-session`, `noko-store-sqlite`, `noko-loop`) | `8ea04bb` | Merged & cleaned |
| `IMPL-04B` | Phase 4B Core (`noko-runner` + D18 Stall Watchdog + nested/fanout, `noko-distributed`, `noko-specialist`, `noko-observe`, `noko-surface`) | `6e21f5f` | Merged & cleaned |
| D22 | Workflow Node Container Selection & Registered Environment Default Container (`decisions.md`, `p6-sandbox-publicweb.md`, `p7-cli-noko-root.md`) | `e10aeb7` | Recorded on `main` |
| Option A | Narrowed `default-members` to core/CLI + `cargo-hakari` (`crates/foundation/noko-workspace-hack` + `.config/hakari.toml` with `noko-surface` & SQLite isolation excludes) | `2c9f8c4` | Landed on `main` |

---

## 2. Checkpointed Wave Ready for Continuation (`IMPL-05`)

- **Worktree**: `/Users/taco/gits/tacogips/noko-impl-05`
- **Branch / HEAD**: `impl/p5-work-dirtxn-retention-pkg-registry` @ `4527713`
- **Session Store**: `/Users/taco/.riela/sessions-noko-impl-05`
- **Verified**: `cargo fmt -- --check`, `cargo clippy --all-targets --locked -- -D warnings`, and `cargo nextest run --locked` (**`1,030 / 1,030` passed in `10.825s`**) **all pass**; `0` files `>= 1,000` lines; Privacy Gate passed.
- **Completed (3 / 5 crates + `noko-fsafe` ops)**:
  - `crates/core/noko-work`: 49 files, 5,198 LOC
  - `crates/core/noko-dirtxn`: 15 files, 1,252 LOC (including `0o755` pre-seal journal directory fix)
  - `crates/core/noko-retention`: 24 files, 3,171 LOC
  - `crates/foundation/noko-fsafe`: `ops.rs` + `tests/fsafe_ops.rs`
- **Remaining (2 / 5 crates — already planned in `noko-impl-05/impl-plans/active/p5-06*.md` / `p5-pkg-registry.md`)**:
  1. `crates/core/noko-pkg` (2 LOC scaffold)
  2. `crates/core/noko-registry` (2 LOC scaffold)
- **Resume Action**: Launch a focused `IMPL-05-CONT` `riela` run in `/Users/taco/gits/tacogips/noko-impl-05` scoped strictly to `noko-pkg` and `noko-registry`. Once complete, verify, merge into `main`, run `cargo hakari generate && cargo hakari manage-deps --yes` (preserving `noko-surface` exclusion), and immediately delete `noko-impl-05/target` and remove the worktree.

---

## 3. Queued Waves (Launch Only When User Resumes)

1. **`IMPL-06`** (`impl/p6-server-sandbox-publicweb-pluginhost`, depends on `IMPL-05`):
   - Plans: `p6-server-http-graphql.md`, `p6-sandbox-publicweb.md`, `p6-plugin-host-catalog.md`.
   - **Must include D22**: `Runtime::Default` in `noko-workflow` + `ContainerSelection::{Default, Concrete(ContainerTarget)}` and per-environment `ContainerRegistry` (`~/.noko/nokoapp/containers.toml` + `NOKO_DEFAULT_CONTAINER_{RUNTIME,IMAGE,PROFILE}`) in `noko-sandbox`.
2. **`IMPL-07`** (`impl/p7-cli-noko-root`, depends on `IMPL-06`):
   - Plans: `p7-cli-noko-root.md`, `p7-bots-pairing.md`, `p7-ask-routing.md`.
   - **Must include D22**: `noko sandbox container {list,register,remove,default,show}` CLI subcommands.
3. **End-to-End CLI Smoke Tests & Adversarial Review Loop** (after `IMPL-07` merges):
   - Build and smoke-test real `noko` CLI and official `noko-*` plugin binaries.
   - Run a final `riela` adversarial review & improvement pass across the entire CLI + plugin workspace (also cleaning up remaining `unused_dependencies` warnings).
   - Verify `cargo fmt -- --check`, `cargo clippy --workspace --all-targets -- -D warnings`, `cargo nextest run --workspace --locked`, `noko-archtest`, `cd formal && lake build`, Privacy Gate, and `0` leftover worktrees.
   - **STOP before Phase 8 GPUI Desktop Dashboard (`noko-app`).**

---

## 4. Shared Environment & Hygiene Reminders

```bash
export CARGO_TERM_QUIET=true
export CARGO_HOME="/Users/taco/gits/tacogips/noko/.mise/cache/cargo"
export SCCACHE_DIR="/Users/taco/gits/tacogips/noko/.mise/cache/sccache"
export RUSTC_WRAPPER="sccache"
```
- Always declare `artifactRoots: ['target', '.mise/cache']` in `riela` prompts.
- Immediately after merging any worktree into `main`, delete `<worktree>/target` and remove `<worktree>` (`rm -rf <wt>/target && git worktree remove <wt> && rm -rf <wt>`).
- Run the Git Email Privacy Gate before every commit/tag/push; never push unless requested.
