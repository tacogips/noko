# Public GraphQL, CLI, and Durable State Integration (`nkjoined67`)

## 1. Purpose and Scope

This document defines the minimal, sound integration design for merging `nkjoined60` with the ten frontier branches in `nkjoined67`:

- `nkrunhost66`, `nkmatrix66` (from `nkjoined60`)
- `nkworkflowcli61`, `nkspecialist61`, `nkmemory61`, `nksessioncli61`, `nkprofile61` (from `nkjoined58`)
- `nkpublicsessions51`, `nkpubliccatalog51` (from `nkjoined48`)
- `nkpublicconsole51` (from `nkjoined60`)

All four handoff notes (`ODIN-HANDOFF-conflicts-1.md` through `ODIN-HANDOFF-conflicts-4.md`) and `ODIN-HANDOFF-conflicts-index.md` have been reconciled, including later branches whose hunks were skipped by `git merge-file` after the first conflict in a file (`nkpublicconsole51` in `odin/webcli/webcli_darwin.odin` and `nkpubliccatalog51` in `odin/workview/public_test.odin`).

### Files in Scope

**Six overlapping files to integrate:**

1. `odin/cmd/noko/lifecycle_darwin.odin` (`nkjoined60` + `nkworkflowcli61`)
2. `odin/cmd/noko/web_dispatch_darwin.odin` (`nkjoined60` + `nkpubliccatalog51` + `nkpublicconsole51`)
3. `odin/webcli/webcli_darwin.odin` (`nkjoined60` + `nkpubliccatalog51` + skipped `nkpublicconsole51`)
4. `odin/webhost/graphql_darwin.odin` (`nkjoined60` + `nkpubliccatalog51` + `nkpublicconsole51`)
5. `odin/workview/public.odin` (`nkjoined60` + `nkpublicsessions51` + `nkpubliccatalog51`)
6. `odin/workview/public_test.odin` (`nkjoined60` + `nkpublicsessions51` + skipped `nkpubliccatalog51`)

**Already cleanly assembled multi-donor files (preserved unchanged):**

- `odin/cmd/noko/main.odin` (`nkjoined60` + `nkworkflowcli61` `workflowcli.claims` + `nkmemory61` `memory_record_main`)
- `odin/operator/tests/check.py` (`nkjoined60` + `nkprofile61` `--profile dev` on `config path`)

**Allowed supporting and test files:**

- `tests/noko_artifact/check.py` (exact two-counter update only)
- `odin/cmd/noko/service_serve.odin` (verified; no change needed unless a direct dispatch word is missing)
- Test files in the allowed set (`odin/webcli/webcli_test.odin`, `odin/webcli/webcli_darwin_test.odin`, `odin/webhost/bootstrap_test.odin`, `odin/webhost/wire_test.odin`, `odin/cmd/noko/lifecycle_darwin_test.odin`, `odin/cmd/noko/service_serve_test.odin`, `odin/cmd/noko/web_dispatch_darwin_test.odin`, `odin/cmd/noko/web_graphql_darwin_test.odin`, `odin/cmd/noko/web_console_darwin_test.odin`, `odin/cmd/noko/web_sessions_darwin_test.odin`, `odin/cmd/noko/web_catalog_darwin_test.odin`, `odin/webdispatch/dispatch_test.odin`).

No changes to `mise.toml`, build logic, transport, permissions, dependencies (`vendor/soko`, `vendor/miko`, `vendor/odin-graphql`), SQLite/Hako/Miko architecture, or signed-off fixtures are permitted.

---

## 2. Architecture and Minimal Public API

The public GraphQL endpoint (`noko serve --graphql-public`) composes independent domain schemas into one frozen `webdispatch.Dispatcher` before listener publication. `webhost` remains a pure transport boundary with no schema or execution imports; `webcli` validates argv and root disjointness before any listener bind; `cmd/noko` owns the composed `Web_Public` context and its domain adapters.

```
argv -> webcli.parse (borrows argv, zero I/O)
     -> webcli.run_host (env opt-ins, root privacy & disjointness checks)
     -> adapter.open = web_public_open -> web_public_open_with
          |-- webProbe                  (always mounted; null instances without --store)
          |-- workflowInstances         (--store + --scope; mutations with --graphql-write + writer)
          |-- workflowSessions          (--graphql-runs; public session reads + family fallback)
          |-- configuration / providers (--profile-dir + --graphql-config / --graphql-provider)
          |-- workflowDefinitionHistory (--graphql-catalog + --graphql-catalog-config)
          |-- publicWorkflowCatalog     (--graphql-catalog* flags; borrows &w.history.root)
          +-- publicConsole             (--graphql-console + --store + --scope [+ --console-*])
          -> webdispatch.mount (freezes schema; refuses domain/field/type collisions)
     -> webhost.serve (owns adapter.ctx; calls web_public_answer per admitted POST /graphql;
                       calls web_public_close exactly once on every exit)
```

Capacity check: `webdispatch.Dispatcher` bounds are `DOMAINS_MAX = 16`, `TYPES_MAX = 96`, `ROOTS_MAX = 48`. Mounting all eight domains simultaneously stays well within these bounds and introduces zero root-field or type-name collisions:

| Domain Key | Root Fields |
| --- | --- |
| `webProbe` | `webProbe` |
| `workflowInstances` | `workflowInstances`, `workflowInstance`, and (with write grant) `createWorkflowInstance`, `updateWorkflowInstance`, `deleteWorkflowInstance` |
| `workflowSessions` | `workflowSessions`, `workflowSession`, `sessionProgress`, `sessionHealth` |
| `configuration` / `providers` | Explicitly named launch-granted config/provider fields |
| `workflowDefinitionHistory` | `workflowDefinitionHistory` |
| `publicWorkflowCatalog` | `workflows`, `workflow`, and (as granted) `registerWorkflow`, `updateWorkflow`, `deleteMutableWorkflow`, `activateWorkflow`, `deactivateWorkflow`, `consolidateWorkflows` |
| `publicConsole` | `consoleInstances`, `consoleInstance`, `opsOverview` |

---

## 3. Exact Reconciliation of the Six Overlapping Files

### 3.1 `odin/cmd/noko/lifecycle_darwin.odin` (`nkjoined60` + `nkworkflowcli61`)

- **`lifecycle_selected(args)`**: preserve the exact union of both donors:
  - `case "activate", "deactivate", "consolidate", "versions", "restore", "register", "self-improve": return true`
  - `case "version": return len(args) >= 2`
  - `case "definition":` unchanged (`dc.definition_action(args[1])` or `"serve"`, `"update-prompt"`, `"undo"`, `"redo"`, `"prune"`, `"purge-history"`).
- **`lifecycle_main(args)`**: preserve the exact union:
  - `case "activate", "deactivate": return activation_main(args)`
  - `case "consolidate": return consolidate_main(args[1:])`
  - `case "versions", "version", "restore": return definition_cli_main(args)`
  - `case "register": return workflow_register_main(args[1:])`
  - `case "self-improve": return workflow_self_improve_main(args[1:])`
  - `definition` tail dispatch unchanged.
- **Non-shadowing invariant**: `lifecycle_selected` runs before `workflowcli.claims(args[2:])` in `odin/cmd/noko/main.odin`. Because `lifecycle_selected` matches only the exact words above, direct catalog CLI verbs (`list`, `show`, `update`, `delete`) continue to reach `workflow_cli_main`, and `checkout`/`create` continue to reach `workflow_copy_main`.

### 3.2 `odin/webhost/graphql_darwin.odin` (`nkjoined60` + `nkpubliccatalog51` + `nkpublicconsole51`)

- Keep imports minimal (`core:mem`, `core:sys/posix`, `lw "../localweb"`, `wr "../webreads"`). No execution or schema packages are imported.
- Preserve `CATALOG_BUNDLES_MAX :: 16` and `Catalog_Launch` from `nkpubliccatalog51`.
- `Graphql_Grants` includes both:
  - `catalog: Catalog_Launch` (`nkpubliccatalog51`)
  - `console: bool` (`nkpublicconsole51`)
  alongside `public`, `scope`, `write`, `config`, `config_count`, `provider`, `provider_count`.
- `Graphql_Config` and `Graphql_Request` include both `catalog_config: string` and `console: Console_Config`, and `graphql_answer` forwards both from `host.graphql.config` into `request`.
- Preserve the four exported console launch helpers from `nkpublicconsole51` (`console_source_bytes`, `console_grant_load`, `console_run_root_open`, `console_run_root_private`) so `cmd/noko` validates console sources and run roots identically to the console HTTP routes.
- Zero-value invariant: a zero `Graphql_Grants`, `Catalog_Launch`, or `Console_Config` grants nothing.

### 3.3 `odin/webcli/webcli_darwin.odin` (`nkjoined60` + `nkpubliccatalog51` + skipped `nkpublicconsole51`)

- **`HELP`**: merge all three donors' usage lines and descriptions so `--graphql-console [--console-source FILE]... [--console-runs ROOT --console-run N ID...]`, the `--graphql-catalog-*` registry options, and `--auth-root`/`--auth-origin` are all documented accurately.
- **`Request`**: retain all fields from all three donors:
  - `auth: webhost.Auth_Config` (`nkjoined60`)
  - `graphql_console: bool` (`nkpublicconsole51`)
  - `graphql_registry: webhost.Catalog_Launch` (`nkpubliccatalog51`)
  All string fields borrow `argv`.
- **`parse(tail)`**:
  - Handle `--graphql-public`, `--graphql-write`, and `--graphql-console` as unattached boolean flags (rejecting duplicates with `"duplicate GraphQL option"` and attached `=...` values).
  - Handle the seven `--graphql-catalog-{registry,source,author,delete,activate,deactivate,consolidate}` boolean flags (rejecting duplicates with `"duplicate GraphQL catalog option"`).
  - Accept value flags from all donors in the flag-recognition switch and value-assignment switch:
    - `--auth-root`, `--auth-origin` (`nkjoined60`)
    - `--graphql-catalog-project`, `--graphql-catalog-project-config`, `--graphql-catalog-local-root`, `--graphql-catalog-bundle`, `--graphql-catalog-consolidate-min`, `--graphql-catalog-consolidate-max` (`nkpubliccatalog51`)
  - Enforce all pairing and prerequisite checks before any I/O:
    - `--auth-root` paired with `--auth-origin`
    - `--graphql-console` requires `--graphql-public` and `--store`/`--scope` (`"--graphql-console needs --graphql-public and --store"`)
    - Any non-zero `request.graphql_registry` requires `--graphql-catalog` (`"the GraphQL catalog registry options need --graphql-catalog"`)
    - `--graphql-catalog-project` paired with `--graphql-catalog-project-config`
    - Existing `--store`/`--scope`, `--editor-*`, `--console-*`, `--graphql-runs`/`--graphql-write`, `--graphql-catalog`/`--graphql-catalog-config`, `--graphql-config`/`--graphql-provider` checks preserved verbatim.
- **Root privacy and disjointness (`console_root_apart`, `console_roots_ok`)**:
  - Restore `console_root_apart` and `console_roots_ok` from skipped `nkpublicconsole51`.
  - Extend the `others` array in `console_root_apart` so console run roots and console source parent directories are checked for symlink-free privacy (`0700`, owned by `geteuid`) and disjointness against **every** other granted root in the merged binary:
    - `request.store.root`, `request.graphql_runs`, `request.graphql_catalog`, `request.graphql_catalog_config`, `request.editor.root`, `request.profile_dir` (from `nkpublicconsole51`)
    - `request.auth.root` (from `nkjoined60`)
    - `request.graphql_registry.project`, `request.graphql_registry.project_config`, `request.graphql_registry.local_root` (from `nkpubliccatalog51`)
    - `writer.at.runs` and parent of `writer.at.definition` when `writer != nil`.
- **`run_host`**:
  - Run `console_roots_ok(request, writer)` when `request.graphql_console` is true, refusing with `"the GraphQL console grants are unsafe or overlap another grant"` (exit 1) before `adapter.open` or `webhost.serve`.
  - Populate `adapter.config.grants.catalog = request.graphql_registry` and `adapter.config.grants.console = request.graphql_console`.
  - Set `if request.graphql_console { adapter.config.console = console }` (carrying `console.read_receipt = read_receipt`).

### 3.4 `odin/cmd/noko/web_dispatch_darwin.odin` (`nkjoined60` + `nkpubliccatalog51` + `nkpublicconsole51`)

- **`Web_Public`**: include both `catalog: Web_Catalog` and `console: Web_Console` alongside existing fields.
- **`web_public_open_with`**:
  - Register domains in deterministic order before a single `webdispatch.mount(&w.dispatcher)`:
    1. `webProbe`
    2. `workflowInstances` (if `config.store.root != ""`)
    3. `workflowSessions` (if `config.services.roots[.Runs] != ""`)
    4. `configuration` and `providers` via `web_public_owner_open`
    5. `workflowDefinitionHistory` via `web_history_register` (if `services.roots[.Catalog] != ""` or `catalog_config != ""`)
    6. `publicWorkflowCatalog` via `web_catalog_register(&w.catalog, &w.dispatcher, &w.history, config)` (if `web_catalog_selected(config.grants.catalog)`). Must run **after** `web_history_register` because `Web_Catalog.root` borrows `&w.history.root`.
    7. `publicConsole` via `web_console_register(&w.console, &w.dispatcher, config, reads.instance)` (if `config.grants.console`).
    8. `webdispatch.mount(&w.dispatcher)`.
  - If any step fails, call `web_public_close(w, allocator)` and return `nil, false`.
- **Owner disjointness**: `web_public_owner_open` already checks `.Config` against `services.roots`, `catalog_config`, and `store.root`; `web_catalog_disjoint` symmetrically checks `catalog.{project, project_config, local_root}` against all `services.roots` (including `.Config`, `.Console`, `.Runs`, `.Catalog`, `.Instances`, `.Definitions`), `catalog_config`, and `store.root`.
- **Ownership & cleanup invariant (`web_public_close`)**:
  - Close domains in strict reverse-borrow order:
    1. `web_catalog_close(&w.catalog)` (closes `project`, `filesystem`, `local` fds, zeroes `w.catalog.secret`, clears `open`; must precede `web_history_close` because `w.catalog.root` points into `w.history.root`)
    2. `web_history_close(&w.history)` (destroys `Definition_Host`, closes `store_fd`/`config_fd`, clears `open`)
    3. `web_console_close(&w.console)` (closes `runs_root` fd if `>= 0`, destroys `virtual.Arena`, clears `workflows`/`runs_root`/`open`)
    4. `mem.zero_explicit(w, size_of(Web_Public))`
    5. `free(w, allocator)`
  - Every domain's `close` proc is a safe no-op when `open == false`, so partial-initialization cleanup leaks no fd, arena, or heap memory.
- **Request-to-context binding (`web_public_answer`)**:
  - Reject (return `nil, false`) before executing any resolver if any mounted resource differs from the request:
    - `request.profile != w.profile`
    - `request.store.root != w.store.root || request.store.scope != w.store.scope`
    - `request.services.roots != w.services.roots`
    - `request.catalog_config != w.history.catalog_config`
    - `web_catalog_selected(request.grants.catalog) != w.catalog.open`
    - `request.grants.console != w.console.open || (w.console.open && !web_console_bound(&w.console, request.console))`
  - Preserve owner request bracketing (`web_owner_begin_request` / `web_config_settle` / `web_owner_end_request`) when `w.configuration.count > 0 || w.providers.count > 0`.

### 3.5 `odin/workview/public.odin` (`nkjoined60` + `nkpublicsessions51` + `nkpubliccatalog51`)

- Keep the two separate `slice.sort_by` calls (`if whole { slice.sort_by(items[:], by_public) } else { slice.sort_by(items[:], by_placement) }`) so `-o:speed` binds one concrete comparator type per call. All three donors converge on identical executable code.

### 3.6 `odin/workview/public_test.odin` (`nkjoined60` + `nkpublicsessions51` + skipped `nkpubliccatalog51`)

- Preserve every `@(test)` identity and assertion from all three donors:
  1. `public_children_break_ties_by_update_then_public_identifier`
  2. `public_select_orders_all_by_identifier_and_children_by_placement` (`nkjoined60`)
  3. `public_whole_selection_orders_by_public_identifier` (`nkpublicsessions51`)
  4. `public_whole_reads_order_by_public_identifier` (`nkpubliccatalog51`, with `tie_board` helper)
  5. `public_time_is_rfc3339_utc`

---

## 4. Service Reservations and Rollout Counters

### 4.1 `odin/cmd/noko/service_serve.odin`

- `SERVICE_RESERVED` must remain sorted, unique, `<= 64` entries, a superset of all prior reservations (`nkcentral35`, `nkgcplan`, `nkadmit35`), and a superset of every direct `args[1] == "..."` dispatch word in `odin/cmd/noko/main.odin`.
- Neither `nkworkflowcli61` (adds subcommands under `"workflow"`) nor `nkmemory61` (routes under `"memory"`) nor any other donor introduces a new top-level `args[1]` word, so `SERVICE_RESERVED` already satisfies every invariant without modification. Implementation should verify this against `odin/cmd/noko/main.odin` and leave `service_serve.odin` untouched unless a gap is found.

### 4.2 `tests/noko_artifact/check.py`

- Update only the two exact counters after confirming the combined rollout scripts and `mise.toml` sites:
  - `ROLLOUT_SCRIPTS = 64` (from `61`, accounting for three additional rollout scripts)
  - `ROLLOUT_MISE_SITES = 66` (from `64`, accounting for `verify:legacy-sessioncli` and `verify:legacy-profile`)
- Keep the file byte-identical to `nkmatrix66/tests/noko_artifact/check.py` except for those two integer constants.

---

## 5. Verification and Test Extension Plan

Several existing verification gates enumerate `@(test)` names explicitly (for example in `odin/webcli/webcli_test.odin` and `odin/cmd/noko/lifecycle_darwin_test.odin`) and `counted.sh` asserts exact test execution counts. Therefore:

- **Never delete, rename, or weaken any donor `@(test)` procedure.**
- Where a file's `@(test)` list is enumerated by an existing gate, invoke new private check helpers from an existing listed `@(test)` procedure (matching the existing pattern in `webcli_test.odin` and `lifecycle_darwin_test.odin`).

### Required Multi-Feature Discriminating Tests

1. **Single-process coexistence (`odin/cmd/noko/web_dispatch_darwin_test.odin`)**:
   - Mount `webProbe`, `workflowInstances`, `workflowSessions` (public session reads), `workflowDefinitionHistory`, `publicWorkflowCatalog` (catalog reads), and `publicConsole` (`consoleInstances`, `consoleInstance`, `opsOverview`) simultaneously in one `Web_Public` context over private synthetic fixtures.
   - Execute queries exercising public session reads (including default `includeChildren: false`), catalog `workflows` reads, console startup reads (`consoleInstances` / `opsOverview`), history reads, and instance reads in the same mounted context, verifying:
     - exact response data and absence of unexpected errors,
     - exact `lw.Graphql_Attempt` slot consumption,
     - operation selection (`operationName`) and invalid-argument refusal without entering services,
     - resource-binding refusal when a request's `console` config or `grants.catalog` disagrees with the mounted `Web_Public`,
     - clean teardown under `ODIN_TEST_FAIL_ON_BAD_MEMORY=true` (zero leaks or bad frees on both full open and partial-open failure).
2. **Combined CLI grammar and root disjointness (`odin/webcli/webcli_test.odin` and `odin/webcli/webcli_darwin_test.odin`)**:
   - Parse a combined launch containing `--graphql-public`, `--store`/`--scope`, `--graphql-runs`, `--graphql-console` + `--console-source`/`--console-runs`/`--console-run`, `--graphql-catalog`/`--graphql-catalog-config` + `--graphql-catalog-*`, `--profile-dir` + `--graphql-config`/`--graphql-provider`, and `--auth-root`/`--auth-origin`.
   - Verify refusal for missing prerequisites (`--graphql-console` without `--store` or `--graphql-public`; `--graphql-catalog-*` without `--graphql-catalog`; unpaired `--auth-root`/`--auth-origin` or `--graphql-catalog-project`/`--graphql-catalog-project-config`) and duplicate flags.
   - Verify `console_roots_ok` refuses a console root overlapping `graphql_registry.project`, `graphql_registry.local_root`, or `auth.root`.
3. **Workflow lifecycle vs direct catalog CLI (`odin/cmd/noko/lifecycle_darwin_test.odin`)**:
   - Extend `check_history_words_stay_selected` to verify `"restore"` is selected alongside `"register"`, `"self-improve"`, `"versions"`, `"version"`, `"activate"`, `"deactivate"`, `"consolidate"`, and `"definition ..."`, while direct `workflowcli` verbs (`"list"`, `"show"`, `"update"`, `"delete"`) and `"checkout"`/`"create"` remain unselected by `lifecycle_selected`.
4. **Workview ordering (`odin/workview/public_test.odin`)**:
   - All five donor tests present and passing.
5. **Independent review & verification gates**:
   - This design requires independent Neon design review before implementation proceeds.
   - Verification owns the 2727-path snapshot check, 56 preflight steps (Odin `-vet`, Lean, Quint, enum/reserved checks, `tests/noko_artifact/check.py`), `noko:raven`, focused `runhost` regression tests, CLI matrix, window controls, and combined `cmd/noko`, `webcli`, and `webhost` tests under `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`.
   - Final independent Neon review covers all combined routes, donor coverage preservation, ownership, test quality, hardcoding, and readability.
