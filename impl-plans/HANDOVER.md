> **2026-12-02 update:** Phase 7 is complete pending commit (core gate accepted); Phase 8 is skipped. W8-REC-06 is resolved by reproof of all three WebPublicIpGuard theorems without `bv_decide`. Phase 9 O1/O2 reached 818/818 oracle coverage and green `formal:verify`. Extension plan acceptance remains subject to task-specific evidence. See `target/IMPL-07/evidence/P7-90/` and `P7-90-FIX1/`. The historical handover below is superseded where inconsistent.

# noko CLI + D20 Official Plugins — Session Handover

**Updated**: 2026-11-30 (JST)

**Repository**: `/Users/taco/gits/tacogips/noko`

**Phase 5 integration**: `50267f6`. Default-member Nextest passed 1,564 tests with three skipped. All 28 architecture tests, formatting, strict Clippy, and the 132-job Lean build passed. Option A and the zero-dependency `noko-surface` exclusion remain in effect.

**Milestone Boundary**: Complete `noko` CLI + D20 Official Plugins (Phases 0–7) + end-to-end CLI review & iterative improvement loop. **Skip Phase 8 GPUI Desktop Dashboard (`noko-app`).** Desktop work will be handled as a separate project outside this milestone.

---

## 1. Completed and Merged on `main`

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
| `IMPL-05` Part 1 | `noko-work` (5,198 LOC), `noko-dirtxn` (1,252 LOC), `noko-retention` (3,171 LOC), `noko-fsafe` ops + `noko-pkg`/`noko-registry` scaffolds + `cargo-hakari` refresh (`1,030/1,030` core tests, `28/28` `noko-archtest`) | `5b31e6e` | Merged & cleaned |
| `IMPL-05-CONT` | Package and registry implementations, publication rollback, recovery, and archive of both task plans | `50267f6` | Merged |

---

## 2. Next Wave to Launch (`IMPL-06`)

Use the [D25 scope and merge gate](SCHEDULE.md#d25-scope-and-merge-gate) for the active Phase 6 worktree. Remove draft legacy HTTP polling worker and pairing routes and superseded GraphQL roots before merging. Preserve serving admission and core lease fencing.

Create a fresh worktree from `main` on `impl/p6-server-sandbox-publicweb-pluginhost`.
Follow `p6-server-http-graphql.md`, `p6-sandbox-publicweb.md`, and `p6-plugin-host-catalog.md`.
Implement D22 `Runtime::Default`, concrete versus registered default container selection,
and the per-environment `ContainerRegistry`. Verify and merge before starting Phase 7.
Phase 5 evidence is under `target/phase5-completion`.

---

## 3. Waves After Phase 6

1. **`IMPL-07`** (`impl/p7-cli-noko-root`, depends on `IMPL-06`):
   - Reconcile the latest `main` design and Lean modules after the current Phase 6 work and before Phase 7 dispatch. Follow the [current schedule](SCHEDULE.md), including native task and knowledge stores, three-Bot orchestration, and one-hop Tailcat delegation.
   - Plans: core CLI waves use `p7-cli-noko-root.md` and the retained Bot, catalog and scope-policy tasks in `p7-bots-pairing.md`; the extension waves (formerly IMPL-12) use `p7-tasks-knowledge-stores.md`, `p7-bot-drone-orchestration.md` and `p7-tailcat-mesh-delegation.md`. D25 supersedes `p7-ask-routing.md`, legacy pairing and remote forwarding.
   - **Must include D22**: `noko sandbox container {list,register,remove,default,show}` CLI subcommands.
2. **End-to-End CLI Smoke Tests & Adversarial Review Loop** (after `IMPL-07` merges):
   - Build and smoke-test real `noko` CLI and official `noko-*` plugin binaries.
   - Run a final `riela` adversarial review & improvement pass across the entire CLI + plugin workspace (also cleaning up remaining `unused_dependencies` warnings).
   - Verify `cargo fmt -- --check`, `cargo clippy --workspace --all-targets -- -D warnings`, `cargo nextest run --workspace --locked`, `noko-archtest`, `cd formal && lake build`, Privacy Gate, and `0` leftover worktrees.
   - **End this milestone after the CLI and plugin closeout.**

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
