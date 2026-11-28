# Wave 8 Child Plan: Master Rust Execution Schedule (`impl-plans/SCHEDULE.md`)

**Plan ID**: `wave8-schedule-master`
**Status**: Completed
**Wave**: 2 (depends on Wave 1 plan-authoring plans)
**Depends On**: `wave8-p8-plans-shell-watchdog`, `wave8-p8-plans-plugins-packaging`, `wave8-p9-p10-plans-oracle-cutover`
**Design References**: `design-docs/specs/design-verification-cutover.md` (§1, §2.2, §2.5, §2.7, §7, §8), `design-docs/specs/design-gpui-desktop.md` (§7), `design-docs/specs/decisions.md` (D1–D21)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Author the master Rust implementation execution schedule for **noko**:
1. `impl-plans/SCHEDULE.md`

This file sequences **all 46 Rust implementation plans across Phases 0–10 (`IMPL-00` through `IMPL-10`)** into a concrete, dependency-ordered execution schedule **strictly gated by `GATE-0`** (Global `D17`/`D21` Planning Closure Gate). It runs in Wave 2 so it can verify all 5 newly authored Wave 8 Phase 8–10 plan files exist on disk alongside all merged Wave 1–5 plans (`p0-*`..`p4-*`) while accurately marking the 9 Phase 5–7 plans on sibling planning branches (`plan/wave6-work-pkg-registry` and `plan/wave7-server-cli-bots-ask`) as awaiting merge at `GATE-0` without fabricating local copies.

### Reference Sources to Imitate / Trace (Read-Only)
- Structure inspiration: `/Users/taco/gits/tacogips/vemna/impl-plans/SCHEDULE.md` (adapted cleanly to `noko` Rust + GPUI + Lean 4 + `D1`–`D21`, zero Swift/Go migration rules, zero `"gateway"` user-facing terminology).
- Authoritative spec: `design-docs/specs/design-verification-cutover.md` (§1, §2.2, §2.5, §2.7, §7, §8 `W8-REC-01`..`W8-REC-06`).
- Existing local plans on disk: `impl-plans/active/p0-*.md`, `p1-*.md`, `p2-*.md`, `p3-*.md`, `p4-*.md`, plus Wave 1 outputs `p8-gpui-*.md`, `p9-lean-oracle-differential-tests.md`, `p10-cutover-verification.md`.

### Explicit Non-Goals & Forbidden Changes
- Do NOT edit any `impl-plans/active/p*.md` file, `impl-plans/README.md`, `design-docs/`, `formal/`, `src/`, `Cargo.toml`, `mise.toml`, `AGENTS.md`, or `CLAUDE.md`.
- Do NOT fabricate local `p5-*.md`, `p6-*.md`, or `p7-*.md` files in Wave 8 (accurately cite their sibling planning branches `plan/wave6-work-pkg-registry` and `plan/wave7-server-cli-bots-ask`).
- Do NOT write to `/Users/taco/gits/tacogips/vemna` or `/Users/taco/gits/tacogips/riela`.
- Write in English with zero emojis and zero private emails. Do NOT run git commands.

---

## Deliverables and Exact Technical Requirements

### Deliverable 1: `impl-plans/SCHEDULE.md`
Must be crisp, actionable, and well-structured (`< 450` lines), containing:
1. **Precedence & Global Rules**:
   - Binding `D17`/`D21` rule: zero Rust production code begins before `GATE-0` closes.
   - Clean-tree discipline, `gitPush: false`, `CARGO_TERM_QUIET=true` & quiet `nextest` flags, Rust `< 1,000`-line file policy, 5-crate `unsafe_code` ceiling, `D12` zero-gateway surface rule, `D16` standalone Apple rule, `D20` decoupled `noko-plugin.toml` rule, Git Email Privacy Gate, zero tool attribution.
   - Common Rust verification command block (`cargo build --workspace --locked`, `cargo clippy --workspace --all-targets -- -D warnings`, `cargo nextest run --workspace --locked`, `mise run formal:verify`, `mise run audit`, macOS + Linux root & non-root parity).
2. **`GATE-0` — Pre-Implementation Planning Closure Gate (Explicit Checklist)**:
   - Merge sibling planning branches `plan/wave6-work-pkg-registry` (3 Phase 5 plans + 4 `NokoSpec.Runtime.*` modules) and `plan/wave7-server-cli-bots-ask` (6 Phase 6–7 plans + 5 `NokoSpec.Services.*` modules) alongside `plan/wave8-gpui-schedule-cutover` (5 Phase 8–10 plans + `SCHEDULE.md` + 2 `NokoSpec.{Desktop,Audit}.*` modules) onto `main` -> total **46 Rust implementation plans** and **52 Lean 4 leaf modules**.
   - Reconcile `W8-REC-01` / `W3-AMEND-01` (`24` units / `55 -> 59` binaries / `54 -> 58` formulas / `1` cask) in one narrow owner-authorized patch before Phase 0/3/9 `units.toml` activation.
   - Resolve `W8-REC-06` owner-scope prerequisite on the 3 preexisting Wave 4 `WebPublicIpGuard` `bv_decide` theorems before strict Check A passes.
   - Execute full `GATE-0` Check C (fail-fast `lake build` + `rc=1` scans for `sorry`, non-Routine `admit`, prohibited attributes) AND strict Check A + Check B `lake env lean --stdin` audit + `NokoSpec.AuditFixture` negative test (citing `design-docs/specs/design-verification-cutover.md` §7 `GATE-0`).
3. **Complete 46-Plan Execution Schedule (`IMPL-00` through `IMPL-10`)**:
   - Explicitly list EVERY ONE of the 46 plans by exact filename (`impl-plans/active/<name>.md`), its planning wave origin & merge status (`on main`, `Wave 8`, or sibling branch `plan/wave6-*` / `plan/wave7-*`), dependencies, parallelizable lane(s), owning Lean 4 spec modules, and phase exit gate:
     - `IMPL-00` (Phase 0 — 6 plans): `p0-foundation-{workspace,fs-flock,http-retry,sqlite-process,cron-cliargs}.md`, `p0-release-supply-chain.md`
     - `IMPL-01` (Phase 1 — 3 plans): `p1-acp-protocol.md`, `p1-gatewaykit-graphql.md`, `p1-oauth-googleauth.md`
     - `IMPL-02` (Phase 2, parallel with `IMPL-03A`/`IMPL-03B`/`IMPL-04A` — 3 plans): `p2-aiagents-{core-drivers,codex-antigravity,agent-cli-embed}.md`
     - `IMPL-03A` (Phase 3 Google & Productivity, parallel with `IMPL-02`/`IMPL-03B`/`IMPL-04A` — 5 plans): `p3-plugin-{gmail,ganalytics-gdocs-gcal,gmarketing-gservice,ocr-youtube,notion-wrike}.md`
     - `IMPL-03B` (Phase 3 Social/Web/Webhooky/S3/Anydoc & macOS Apple, parallel — 6 plans): `p3-plugin-{x-instagram,meta-tiktok,resend-thread,web-webhooky,s3-anydoc}.md`, `p3-apple-macos.md`
     - `IMPL-04A` & `IMPL-04B` (Phase 4 Workflow Engine, Runner & D18 Watchdog — 9 plans): `p4-{workflow-model-validate,memory-history,session-store,loop-convergence,runner-core,node-stall-recovery,runner-nested-fanout,distributed-controller-worker,specialist-surface-observe}.md`
     - `IMPL-05` (Phase 5 Work, DirTxn/Retention, PkgManager/Registry — 3 plans from `plan/wave6-work-pkg-registry`): `p5-work-runtime.md`, `p5-dirtxn-retention.md`, `p5-pkg-registry.md`
     - `IMPL-06` (Phase 6 Server, Sandbox/PublicWeb, D20 Plugin Host — 3 plans from `plan/wave7-server-cli-bots-ask`): `p6-server-http-graphql.md`, `p6-sandbox-publicweb.md`, `p6-plugin-host-catalog.md`
     - `IMPL-07` (Phase 7 Root CLI, Bots/Pairing/Remotes, Ask Noko — 3 plans from `plan/wave7-server-cli-bots-ask`): `p7-cli-noko-root.md`, `p7-bots-pairing.md`, `p7-ask-routing.md`
     - `IMPL-08` (Phase 8 Native GPUI Desktop & Packaging — 3 plans from Wave 8): `p8-gpui-shell-navigation.md`, `p8-gpui-workflow-watchdog-views.md`, `p8-gpui-plugins-agents-packaging.md`
     - `IMPL-09` (Phase 9 Lean Oracle, Differential Harness, Optional Aeneas, Interop — 1 plan from Wave 8; incremental oracle wiring allowed from `IMPL-00`): `p9-lean-oracle-differential-tests.md`
     - `IMPL-10` (Phase 10 Automated Audit, `px-docs`, Security/Live/Cutover Sign-Off — 1 plan from Wave 8): `p10-cutover-verification.md`
4. **Mermaid Dependency DAG & Critical Path Summary**:
   - Clean `flowchart TD` showing `GATE-0 -> IMPL-00 -> IMPL-01 -> {IMPL-02, IMPL-03A, IMPL-03B, IMPL-04A -> IMPL-04B -> IMPL-05} -> IMPL-06 -> IMPL-07 -> IMPL-08 -> IMPL-09 -> IMPL-10`, highlighting maximum safe parallel lanes and the critical path (`GATE-0 -> IMPL-00 -> IMPL-04A -> IMPL-04B -> IMPL-05 -> IMPL-06 -> IMPL-07 -> IMPL-08 -> IMPL-09 -> IMPL-10`).

---

## Parallel Execution and Edit Safety Protocol
- Runs in Wave 2 strictly AFTER `wave8-p8-plans-shell-watchdog`, `wave8-p8-plans-plugins-packaging`, and `wave8-p9-p10-plans-oracle-cutover` complete.
- Verify every local `impl-plans/active/p{0,1,2,3,4,8,9,10}*.md` file exists on disk before finalizing `impl-plans/SCHEDULE.md`.
- Touch ONLY this plan's declared `writePaths`:
  - `impl-plans/SCHEDULE.md`
  - `impl-plans/active/wave8-schedule-master.md`
- `sharedPaths`: `[]`, `artifactRoots`: `[]`.

---

## Verification Commands and Required Evidence

```bash
set -euo pipefail
test -s impl-plans/SCHEDULE.md
lines=$(wc -l < impl-plans/SCHEDULE.md)
echo "impl-plans/SCHEDULE.md: $lines lines"
test "$lines" -lt 1000
for p in \
  p0-foundation-workspace.md p0-foundation-fs-flock.md p0-foundation-http-retry.md p0-foundation-sqlite-process.md p0-foundation-cron-cliargs.md p0-release-supply-chain.md \
  p1-acp-protocol.md p1-gatewaykit-graphql.md p1-oauth-googleauth.md \
  p2-aiagents-core-drivers.md p2-aiagents-codex-antigravity.md p2-aiagents-agent-cli-embed.md \
  p3-plugin-gmail.md p3-plugin-ganalytics-gdocs-gcal.md p3-plugin-gmarketing-gservice.md p3-plugin-ocr-youtube.md p3-plugin-notion-wrike.md \
  p3-plugin-x-instagram.md p3-plugin-meta-tiktok.md p3-plugin-resend-thread.md p3-plugin-web-webhooky.md p3-plugin-s3-anydoc.md p3-apple-macos.md \
  p4-workflow-model-validate.md p4-memory-history.md p4-session-store.md p4-loop-convergence.md p4-runner-core.md p4-node-stall-recovery.md p4-runner-nested-fanout.md p4-distributed-controller-worker.md p4-specialist-surface-observe.md \
  p8-gpui-shell-navigation.md p8-gpui-workflow-watchdog-views.md p8-gpui-plugins-agents-packaging.md \
  p9-lean-oracle-differential-tests.md p10-cutover-verification.md; do
  test -s "impl-plans/active/$p"
  rg -Fq "$p" impl-plans/SCHEDULE.md
done
for sp in p5-work-runtime.md p5-dirtxn-retention.md p5-pkg-registry.md p6-server-http-graphql.md p6-sandbox-publicweb.md p6-plugin-host-catalog.md p7-cli-noko-root.md p7-bots-pairing.md p7-ask-routing.md; do
  rg -Fq "$sp" impl-plans/SCHEDULE.md
done
rg -n 'GATE-0|W8-REC-01|W8-REC-06|IMPL-00|IMPL-10|plan/wave6-work-pkg-registry|plan/wave7-server-cli-bots-ask' impl-plans/SCHEDULE.md
```
Expected evidence: all 37 local Rust plans exist on disk and are referenced in `impl-plans/SCHEDULE.md`, all 9 sibling-branch plans (total 46 plans) are referenced with their branch origins, and `GATE-0`/`W8-REC-01`/`W8-REC-06` are explicitly present.

---

## Completion Criteria
- [x] `impl-plans/SCHEDULE.md` authored referencing all 46 Rust implementation plans, 52 Lean 4 modules, `GATE-0` (with `W8-REC-01` and `W8-REC-06`), `IMPL-00`..`IMPL-10`, and Mermaid critical-path DAG.
- [x] Verification commands pass with exit status `0` and file under 1,000 lines.
- [x] Progress Log updated.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Waiting on Wave 1 plan-authoring deliverables.
**Blockers**: None.

### Session: 2026-11-28 (Implementation)
**Tasks Completed**: Authored the master schedule, phase inventory, formal inventory, GATE-0 and dependency graph.
**Verification**: Plan-declared static checks executed on the final schedule; logs are under `tmp/plan-wave8-gpui-schedule-cutover/wave8-schedule-master/`.
**Blockers**: None for this plan. Sibling integration and formal review remain downstream.
