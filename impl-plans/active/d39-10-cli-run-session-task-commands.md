# Implementation Plan: D39-10 `run`, `node`, `rrun`, `call-step`, `workflow-call`, `session`, `loop`, `task`, and `specialist` CLI Flag Removal

- **Plan ID**: `d39-10-cli-run-session-task-commands`
- **Status**: `Ready`
- **Wave**: `3`
- **Depends On**:
  - `d39-07-composition-config-cli-router`
- **Design References**:
  - `design-docs/specs/design-config-db-workflows.md` (§2.3, §4.4, §6.2)
  - `design-docs/specs/command.md` (§4.1, §4.4, §4.5, §4.6, §4.7, §4.8)
  - `design-docs/specs/decisions.md` (`D39`)
- **Write Paths**:
  - `src/commands/run.rs`
  - `src/commands/run/attachments.rs`
  - `src/commands/run/dotenv.rs`
  - `src/commands/run/execute.rs`
  - `src/commands/run/host_grants.rs`
  - `src/commands/run/remote.rs`
  - `src/commands/node.rs`
  - `src/commands/rrun.rs`
  - `src/commands/call_step.rs`
  - `src/commands/workflow_call.rs`
  - `src/commands/exec/mod.rs`
  - `src/commands/session.rs`
  - `src/commands/session/baseline.rs`
  - `src/commands/session/gates.rs`
  - `src/commands/session/inspect.rs`
  - `src/commands/session/loops.rs`
  - `src/commands/session/loops/promote_capture.rs`
  - `src/commands/session/mutations.rs`
  - `src/commands/session/prune.rs`
  - `src/commands/session/resume.rs`
  - `src/commands/work/task.rs`
  - `src/commands/work/task/local.rs`
  - `src/commands/work/task/remote.rs`
  - `src/commands/work/task/run.rs`
  - `src/commands/work/specialist.rs`
  - `src/commands/work/specialist/execution.rs`
  - `target/d39-build/d39-10-cli-run-session-task-commands`
- **Shared Paths**: `[]`
- **Artifact Roots**:
  - `target/d39-build/d39-10-cli-run-session-task-commands`

## 1. Intent & Repository Context

Remove all per-command runtime path override CLI flags (`--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--event-root`, `--runtime-environment-file`, `--from-registry`) across `run`, `node`, `rrun`, `call-step`, `workflow-call`, `session *`, `loop *`, `task *`, and `specialist *`, wiring every command strictly to `LocalSessionStore::open_configured(ctx)`, `ctx.runtime_config()?.paths.{database,artifact_root,event_root}`, and the DB-only workflow resolver (`resolve_db_workflow`).

## 2. Non-Goals & Forbidden Changes

- Do NOT modify `src/composition/`, `src/commands/workflow*`, `src/commands/work/package*`, `src/commands/services*`, `src/commands/maintenance*`, or `src/commands/plugin*`.
- Do NOT remove valid non-path execution flags (`--variables`, `--working-dir`, `--scope`, `--mock-scenario`, `--stall-*`, `--endpoint`, `--max-steps`, etc.).
- Keep every touched `.rs` file strictly under `1000` lines.

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `src/commands/run.rs`, `src/commands/session/prune.rs`, `src/composition/session_store.rs:LocalSessionStore::open_configured`.

1. `src/commands/run.rs` & `src/commands/run/{attachments.rs,dotenv.rs,execute.rs,host_grants.rs,remote.rs}`:
   - Remove `--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--runtime-environment-file`, and `--from-registry` from argument parsing (unrecognized flag -> `UsageError` -> exit `2`) and help text.
   - Open SQLite via `LocalSessionStore::open_configured(ctx)`, source artifact root from `ctx.runtime_config()?.paths.artifact_root`, and resolve workflow `<id>` strictly via `resolve_db_workflow` (no filesystem path heuristics or `WorkflowRef::Path`).
2. `src/commands/{node.rs,rrun.rs,call_step.rs,workflow_call.rs,exec/mod.rs}`:
   - Remove `--session-store`, `--artifact-root`, and `--workflow-definition-dir` from option parsers and help text; wire `LocalSessionStore::open_configured(ctx)`, `ctx.runtime_config()?.paths.artifact_root`, and DB workflow resolution.
3. `src/commands/session.rs` & `src/commands/session/{baseline.rs,gates.rs,inspect.rs,loops.rs,mutations.rs,prune.rs,resume.rs}`:
   - Remove `--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--event-root`, and `--from-registry` across all `session *` and `loop *` subcommands (`list`, `latest`, `status`, `continue`, `step-runs`, `export`, `logs`, `reconcile`, `monitor`, `prune`, `loop start|promote|status|evidence|gates|list|history|recover|stats|diff|findings|baseline|regress`).
   - `session prune` operates directly on the single configured database (`ctx.runtime_config()?.paths.database`) and artifact root (`ctx.runtime_config()?.paths.artifact_root`).
   - `session monitor` reads event root strictly from `ctx.runtime_config()?.paths.event_root`.
   - `session/gates.rs` and `session/loops/promote_capture.rs`: replace `temporary-workflows` / `MutableRegistry` / `noko_registry::catalog::resolve_workflow` / `BundleSource::direct` filesystem workflow resolution with SQLite DB workflow lookup (`resolve_db_workflow` / `LocalSessionStore::open_configured(ctx)`).
4. `src/commands/work/task.rs` & `src/commands/work/task/{local.rs,remote.rs,run.rs}`:
   - Remove `--session-store` across all `task *` subcommands; open via `LocalSessionStore::open_configured(ctx)`.
5. `src/commands/work/specialist.rs` & `src/commands/work/specialist/execution.rs`:
   - Remove `temporary-workflows` / `MutableRegistry` filesystem workflow lookups and route specialist workflow resolution strictly through SQLite `workflows`.

## 4. Key Pitfalls & What Not To Do

- Do NOT leave `--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--event-root`, `--runtime-environment-file`, or `--from-registry` accepted as silent no-ops: every removed flag MUST fail with `UsageError` (exit code `2`)!
- Do NOT allow `noko run ./some/dir/workflow.json` to fall back to filesystem loading: `noko run <id>` resolves strictly by registered workflow ID in SQLite (direct local package runs use `noko package run <dir>` / `noko package temp-run <dir>` via `temp.ephemeral_workflows`).

## 5. Test Cases

- Parsing `noko run demo --session-store /tmp/s`, `--artifact-root /tmp/a`, `--workflow-definition-dir /tmp/w`, `--runtime-environment-file /tmp/e`, `--from-registry` -> `Err(UsageError)` (exit `2`).
- Parsing `noko node run x --session-store /tmp/s`, `noko call-step ... --workflow-definition-dir /tmp/w`, `noko session list --session-store /tmp/s`, `noko session monitor --event-root /tmp/e`, `noko session prune --artifact-root /tmp/a`, `noko task list --session-store /tmp/s`, `noko loop start x --from-registry` -> `Err(UsageError)` (exit `2`).

## 6. Verification Commands

- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-10-cli-run-session-task-commands" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-10-cli-run-session-task-commands/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko --lib -E 'test(commands::run) | test(commands::session) | test(commands::work::task) | test(commands::node)'` — exit `0`.
- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-10-cli-run-session-task-commands" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-10-cli-run-session-task-commands/build" mise exec -- cargo check -p noko --bins` — exit `0`.
- `CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko -- --check` — exit `0`.

## 7. Completion Criteria

- [ ] Zero `--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--event-root`, `--runtime-environment-file`, or `--from-registry` flags remain in any file listed in `Write Paths`.
- [ ] All commands open SQLite via `LocalSessionStore::open_configured(ctx)` and resolve workflows from SQLite.
- [ ] Every touched `.rs` file `< 1000` lines; `cargo check -p noko --bins` passes.

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 2)

- **Decision**: Preventively authorized disjoint `target/d39-build/d39-10-cli-run-session-task-commands` in both `writePaths` and `artifactRoots`, and updated §6 verification commands to set `NOKO_SCCACHE=0`, `CARGO_TARGET_DIR`, and `CARGO_BUILD_BUILD_DIR` inside that artifact root.

## Progress Log

- _Pending Wave 3 execution._
