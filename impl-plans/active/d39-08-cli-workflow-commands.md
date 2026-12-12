# Implementation Plan: D39-08 DB-Backed `noko workflow` Commands & Lossless Collision-Free Export

- **Plan ID**: `d39-08-cli-workflow-commands`
- **Status**: `Ready`
- **Wave**: `3`
- **Depends On**:
  - `d39-07-composition-config-cli-router`
- **Design References**:
  - `design-docs/specs/design-config-db-workflows.md` (§4.2, §4.4, §5.1, §5.2.2, §6.1, §6.2)
  - `design-docs/specs/command.md` (§4.1)
  - `design-docs/specs/decisions.md` (`D39`)
- **Write Paths**:
  - `src/commands/workflow.rs`
  - `src/commands/workflow/show.rs`
  - `src/commands/workflow/import.rs`
  - `src/commands/workflow/export.rs`
  - `src/commands/workflow/list.rs`
  - `src/commands/workflow/register.rs`
  - `src/commands/workflow/lifecycle.rs`
  - `src/commands/workflow/validate.rs`
  - `src/commands/workflow/inspect.rs`
  - `src/commands/workflow/definition.rs`
  - `src/commands/workflow/definition_parents.rs`
  - `src/commands/workflow/definition_preview.rs`
  - `src/commands/workflow/versions.rs`
  - `src/commands/workflow/self_improve.rs`
  - `src/commands/workflow/consolidate.rs`
  - `src/commands/workflow/copy.rs`
  - `src/commands/workflow/manifest.rs`
  - `target/d39-build/d39-08-cli-workflow-commands`
- **Shared Paths**: `[]`
- **Artifact Roots**:
  - `target/d39-build/d39-08-cli-workflow-commands`

## 1. Intent & Repository Context

Migrate the entire `noko workflow` command family to SQLite-only compact-JSON storage (`LocalSessionStore::open_configured(ctx)`), adding `workflow show [--compact]`, `workflow import <path>...`, and lossless `workflow export <id> [--file|--dir|--compact]`, updating `list`, `register`, `update`, `delete`, `validate`, `activate|deactivate`, `inspect|usage|status`, `versions|version|restore`, `definition`, `consolidate`, and `self-improve` to use the single claim-aware `noko-store-sqlite::workflows` seam, and removing `--workflow-definition-dir`, `--session-store`, `--mutable`, and `--exclude-mutable`.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify `src/composition/`, `src/cli/`, `src/commands/work/`, or any file outside `src/commands/workflow*`.
- Do NOT allow `workflow register|import|update|delete|definition` to mutate or overwrite `source_kind = 'package'` rows.
- Keep `src/commands/workflow/definition.rs` (currently `769` lines) and all other files strictly under `1000` lines; put new subcommands in dedicated sibling files (`show.rs`, `import.rs`, `export.rs`).

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `src/commands/workflow/register.rs`, `src/commands/workflow/list.rs`, `src/composition/execution/resolve.rs:resolve_db_workflow`, `src/composition/package_sync.rs:resolve_orphan_claim_outside_tx`.

1. `src/commands/workflow.rs`:
   - Route new subcommands `show`, `import`, `export` alongside `list`, `register`, `update`, `delete`, `validate`, `activate`, `deactivate`, `inspect`, `usage`, `status`, `versions`, `version`, `restore`, `definition`, `consolidate`, `checkout`, `create`, `self-improve`, `manifest`.
   - Reject `--workflow-definition-dir`, `--session-store`, `--mutable`, `--exclude-mutable` with exit code `2` (usage error).
2. `src/commands/workflow/show.rs` (new):
   - `noko workflow show <id> [--compact] [--scope auto|user|project] [--output text|json]`:
     - Loads caller-visible row via `resolve_db_workflow` / `lookup_visible_workflow`.
     - Default `--output text`: pretty-prints `definition_json` via `serde_json::to_string_pretty`.
     - With `--compact`: prints stored compact `definition_json` verbatim (zero added whitespace).
     - With `--output json`: emits structured metadata + `definition` + `payloads` (`id`, `digest`, `sourceKind`, `sourceScope`, `sourceStoreRoot`, `sourcePackage`, `active`, `revision`, `updatedAt`, `definition`, `payloads`).
3. `src/commands/workflow/import.rs` (new):
   - `noko workflow import <path>... [--overwrite] [--output text|json]`:
     - Accepts single workflow files (`.json`/`.yaml`/`.toml`), single bundle directories (`workflow.json`), or legacy directories containing `*/workflow.json`.
     - Materializes EVERY discovered bundle via `materialize_bundle_for_db`, validates EVERY workflow via `DefaultValidator::validate_with_payloads`, and commits ALL rows (`source_kind = 'user'`) in ONE `BEGIN IMMEDIATE` transaction (rolling back completely if ANY workflow fails validation, hits a claim, or conflicts with an existing row without `--overwrite`; NEVER overwriting `source_kind = 'package'`).
4. `src/commands/workflow/export.rs` (new):
   - `noko workflow export <id> [--file <path>] [--dir <dir>] [--compact] [--scope auto|user|project] [--output text|json]`:
     - Single-file workflow (`payloads_json == "{}"` AND zero `workflow_assets`): writes pretty-printed JSON (or stored compact JSON with `--compact`) to stdout or `--file <path>`.
     - Multi-file / payload-or-asset workflow without `--dir`: **fail closed** (exit `1`) with explicit diagnostic requiring `--dir <dir>`.
     - With `--dir <dir>` (exact D39 §5.1 collision-free allocator):
       1. Compute `OccupiedRoots = { "workflow.json" } ∪ { first_segment(a).to_ascii_lowercase() | a ∈ workflow_assets.relative_path }`.
       2. If `payloads_json` is non-empty, pick the first top-level directory `P` from `"nodes"`, `".noko-exported-payloads"`, `".noko-exported-payloads-1"`, `".noko-exported-payloads-2"`, ... (`k = 1, 2, ...`) whose lowercase name is NOT in `OccupiedRoots`.
       3. Within `P`, for each `(nodeId, payload)` sorted by `nodeId`, pick `<P>/<nodeId>.json` (or `<P>/<nodeId>-1.json`, `-2.json`, ... if an earlier node ID collides under ASCII case-folding) and write full payload JSON (preserving `requiredEnvironment`, `agentEnvironment`, `apiKeyEnvironment`, etc.) with `O_CREAT | O_EXCL` (`OpenOptions::create_new(true)`).
       4. Write `<dir>/workflow.json` wiring every payload-backed node via `{"id": "<nodeId>", "nodeFile": "<allocated-relative-path>", ...}` (preserving `NodeRef` metadata such as `stallRecovery` and node-level `requiredEnvironment`, keeping non-payload nodes inline).
       5. Reconstruct every `workflow_assets` row under `<dir>/<relative_path>` (`0700` dirs for `asset_kind = 'dir'` including empty directories, SHA-256-verified `0700`/`0600` regular files for `asset_kind = 'file'`).
5. `src/commands/workflow/{list.rs,register.rs,lifecycle.rs,validate.rs,inspect.rs,definition.rs,versions.rs,self_improve.rs,consolidate.rs,copy.rs}`:
   - `list.rs`: DB-only listing with `--source user|package`, `--package <name>`, `--scope auto|user|project`, `--activation active|deactivated`, `--description <text>`; zero filesystem scanning.
   - `register.rs`: Materializes file/dir/stdin (`-`), validates via `DefaultValidator::validate_with_payloads`, writes compact JSON (`source_kind = 'user'`, optional `--id`, `--overwrite`); rejects `--mutable` with exit `2`; uses `resolve_orphan_claim_outside_tx` retry once on stale pre-journal claim.
   - `lifecycle.rs`: DB-backed `update <id> <path|-> [--expected-revision <n>]`, `delete <id>` (rejects package-owned rows and active-session-pinned rows), `activate <id>`, `deactivate <id>`.
   - `validate.rs`: Validates DB workflow `<id>` OR external file/bundle via `--file <path>` through `DefaultValidator::validate_with_payloads` without mutating SQLite; removes `--workflow-definition-dir`.
   - `inspect.rs`: Loads caller-visible DB workflow (removes `--workflow-definition-dir`).
   - `definition.rs`, `versions.rs`, `self_improve.rs`, `consolidate.rs`: Open via `LocalSessionStore::open_configured(ctx)` (remove `--session-store` & `--workflow-definition-dir`) and route all catalog publications through the shared claim-aware + ownership-aware + `DefaultValidator::validate_with_payloads` write seam!

## 4. Key Pitfalls & What Not To Do

- Do NOT write exported payload files into `"nodes"` when `"nodes"` is occupied by a regular-file asset OR an asset directory (`contextPath: "nodes"`)! Always skip any top-level name in `OccupiedRoots` so re-import never captures exported payloads as spurious execution assets and regular-file assets at BOTH `nodes` and `.noko-exported-payloads` fall back cleanly to `.noko-exported-payloads-1`.
- Do NOT strip `requiredEnvironment` or `stallRecovery` when emitting `workflow.json` and `<P>/<nodeId>.json` in `export.rs`.
- Do NOT silently drop payloads or assets when exporting a bundle workflow without `--dir`.

## 5. Test Cases

- `workflow export --dir` unit tests covering: (a) clean workflow -> `nodes/worker.json`; (b) asset at `nodes/worker.json` -> `.noko-exported-payloads/worker.json`; (c) regular-file assets blocking BOTH `nodes` AND `.noko-exported-payloads` -> `.noko-exported-payloads-1/worker.json` plus case-colliding `Worker`/`worker` -> `Worker.json` + `worker-1.json`; (d) round-trip re-import preserves `requiredEnvironment: ["TOKEN"]`, `stallRecovery`, empty `image/` dir, and populated `app..data/input.txt`.
- `workflow export` without `--dir` on workflow with payloads or assets -> fails closed with exit `1`.
- `workflow show` pretty-prints by default and prints verbatim compact JSON with `--compact`.
- `workflow import` with one valid and one invalid workflow -> rolls back completely (zero rows inserted).
- `workflow delete`/`update`/`definition update` on a `package`-owned row -> fails closed with `OwnershipConflict`.

## 6. Verification Commands

- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-08-cli-workflow-commands" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-08-cli-workflow-commands/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko --lib -E 'test(commands::workflow)'` — exit `0`.
- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-08-cli-workflow-commands" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-08-cli-workflow-commands/build" mise exec -- cargo check -p noko --bins` — exit `0`.
- `CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko -- --check` — exit `0`.

## 7. Completion Criteria

- [ ] `workflow show`, `workflow import`, `workflow export` implemented and routed in `src/commands/workflow.rs`.
- [ ] All `src/commands/workflow/*` subcommands operate strictly against SQLite via `LocalSessionStore::open_configured(ctx)` with zero filesystem workflow scanning.
- [ ] `--workflow-definition-dir`, `--session-store`, `--mutable`, and `--exclude-mutable` rejected with exit `2`.
- [ ] Every touched `.rs` file `< 1000` lines; `cargo check -p noko --bins` and scoped tests pass.

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 2)

- **Decision**: Preventively authorized disjoint `target/d39-build/d39-08-cli-workflow-commands` in both `writePaths` and `artifactRoots`, and updated §6 verification commands to set `NOKO_SCCACHE=0`, `CARGO_TARGET_DIR`, and `CARGO_BUILD_BUILD_DIR` inside that artifact root.

## Progress Log

- _Pending Wave 3 execution._
