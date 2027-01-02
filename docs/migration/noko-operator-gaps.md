# Operator command gaps

Slice `noko-operator-gaps`, designed on commit `2657991e`. Historical reference is Rust commit `a5e62e1a`. This document is the design. `workflow export` and `workflow import` are implemented as described below and checked by `mise run verify:operator-gaps`; section 1 records the state before that work, and section 12 stays open.

## 1. Verified gap

The audit of 2026-12-23 listed ten operations. The binary built from this commit with `mise run build:noko` shows that eight of them work. **Only `workflow export` and `workflow import` are absent.** Do not reimplement the other eight.

| Operation | State at `2657991e` | Evidence |
| --- | --- | --- |
| `workflow list`, `show`, `update`, `delete` | Present | Routed at `odin/cmd/noko/main.odin:596` by `workflowcli.claims` (`odin/workflowcli/workflowcli.odin:126`) to `workflow_cli_main` (`odin/cmd/noko/workflow_cli_darwin.odin:293`). The `scenario` of `tests/workflow_cli/check.py` passed on the built binary. |
| `workflow restore` | Present | Routed at `main.odin:581` by `lifecycle_selected` (`odin/cmd/noko/lifecycle_darwin.odin:27`), then to `definition_cli_main` (line 46). Covered by the same passing scenario. |
| `session rerun` | Present | Routed at `main.odin:397`. `sessioncli.needs_recovery` (`odin/sessioncli/decide.odin:135`) selects the sessions that `odin/cmd/noko/session_commands_darwin.odin:239` passes to `runhost.session_recover`. `Refuse_Unavailable` is only the first, lockless answer. `check.py`, `journeys.py` and `parity.py` of `tests/session_commands` passed on the built binary, including a fresh rerun, `--preserve-history` and refusals that leave the source unchanged. |
| `specialist execute`, `specialist serve --once` | Present | Routed at `main.odin:463` by `specialistcli.leaf_of` to `specialist_execute` and `specialist_serve` (`odin/cmd/noko/specialist_exec_darwin.odin:322` and `:604`). See the qualification below. |
| `workflow export` | **Absent** | `noko workflow export x out` prints `noko: workflow: usage` and exits 2. `workflowcli.Verb` (`odin/workflowcli/workflowcli.odin:9`) has no such verb, so it falls to `flowgraph.process_main` at `main.odin:604`. |
| `workflow import` | **Absent** | `noko workflow import f` does the same. |

`workflow definition export|import` and `workflow catalog export|import` exist. They have a different grammar and do not replace the two direct verbs.

**Qualification for specialist.** The unmodified binary could not run the specialist cases here. The product refuses a private directory whose ancestors are writable by others, and `/Volumes/Samsung SSD` is mode 0775. A scratch copy of the sources, with only the two ancestor mode checks relaxed (`odin/cmd/noko/catalog_darwin.odin:25` and `odin/specialisthost/store_darwin.odin:73`), was built with `-o:none`. On that build `cli_cases`, `execution_cases`, `agent_cases`, `store_cases` and `transport_cases` of `tests/specialist_lifecycle/check.py` all passed with the scripted offline agent. This shows the operations are implemented. It is not a pass of `verify:specialist-lifecycle`.

The comment at `main.odin:460` that says execute and serve are not ported is stale and probably misled the audit.

### Baseline gate failure to repair in this slice

`verify:specialist-catalog` is in the gate list and **fails on the unmodified commit** when its run directory is on this volume: `noko: specialist catalog path refused`. The cause is the ancestor rule in `catalog_directory_allowed` (`odin/cmd/noko/catalog_darwin.odin:25`). The same `-o:none` executable, in an owned mode 0700 directory with no `.noko`, prints `{"cards":[]}` below the per-user temporary directory and refuses below `/Volumes/Samsung SSD`, whose root is mode 0775.

The product rule is correct and stays. The defect is in the harness: `tests/specialist_catalog/check.py` puts its private fixtures below the Raven run directory without checking that the product accepts private roots there. The repair places only the fixtures below the per-user temporary directory when the Raven run directory has an ancestor that others can write, as `private_scratch` in `tests/direct_run/check.py` already does. Logs, binaries and traces stay in the Raven run directory. No assertion, mutant, trace or theorem changes. A new case checks that a writable ancestor is refused, so moving the fixtures does not hide the rule. `tests/specialist_lifecycle/check.py` has the same defect and gets the same repair.

Both harness repairs are in place. `mise run --jobs 2 verify:specialist-catalog` and `mise run --jobs 2 verify:specialist-lifecycle` then passed in both build modes, without a production change.

## 2. User journey

An operator backs up workflows, moves them to another catalog and reloads them.

```text
noko workflow export daily                       # definition on stdout
noko workflow export daily --file out/daily.json # one file, parents created
noko workflow export daily --dir bundle          # bundle/workflow.json
noko workflow import bundle more.json flows/     # all or nothing
noko workflow import bundle --overwrite          # new revision
noko workflow versions daily                     # the earlier revision is still listed
noko workflow restore daily 1 --yes              # and can be restored
```

## 3. Command contract

Sources: `src/commands/workflow/export.rs`, `import.rs` and `db_helpers.rs` at `a5e62e1a`.

```text
noko workflow export ID [--file PATH | --dir DIR] [--compact] [--scope auto|user|project] [--output text|json]
noko workflow import PATH... [--overwrite] [--output text|json]
```

Exit 0 on success, 2 for argument errors, 1 for everything else. Refusals leave stdout empty. Argument errors are decided before any path, stdin or catalog is touched. As in Rust, neither verb reads stdin. `-` is an ordinary path.

Usage diagnostics (exit 2):

| Case | stderr |
| --- | --- |
| A removed flag, attached or not | the existing `has been removed` message |
| Export without ID | `missing workflow id` |
| Export with `--file` and `--dir` | `--file and --dir cannot be combined` |
| Import without a path | `workflow import requires at least one path` |
| Other | the messages `workflowcli.parse` already gives the sibling verbs |

### Output

JSON is compact, with sorted keys and one final newline. That is the rule of the sibling verbs and of the recorded decision `D-CUTOVER-JSON-ORDER`.

| Form | text | json |
| --- | --- | --- |
| export to stdout | the definition, then a newline | `{"definition":{...},"id":"daily"}` |
| export `--file` | the path | `{"file":"/abs/out/daily.json","id":"daily"}` |
| export `--dir` | the path | `{"dir":"/abs/bundle","files":["workflow.json"],"id":"daily"}` |
| import | one ID per line in input order | `{"count":1,"imported":[{"digest":"<hex>","id":"daily","revision":1}]}` |

* The rendered definition is exactly what `workflow show` prints: two-space pretty by default, one line with `--compact`. Number text is preserved. A written file has no final newline, as in Rust.
* The reported path is the argument if absolute, otherwise the working directory, `/`, and the argument as spelled.
* `digest` is the catalog revision digest, the SHA-256 of the stored bytes. Reformatting changes it. `workflow checkout` is the byte-exact copy.
* Export reads deactivated workflows too. Hidden and missing ones give `unknown workflow 'ID'`.

### Import sources

Each argument is resolved against the working directory with `definition_cli_path`, then classified without following links.

1. A symbolic link: `import path must not be a symlink: PATH`.
2. A regular file is one source.
3. A directory with a regular `workflow.json` is one bundle source.
4. Any other directory is scanned one level, in byte order of names. A link anywhere in it gives `import directory contains symlink: PATH`. Child bundles and workflow files (`json`, `yaml`, `yml`, `toml`, case-insensitive) are sources. Other entries are ignored. None found gives `no workflow files or bundles found in 'PATH'`.
5. Any other kind: `import path is neither a file nor a directory: PATH`.
6. Missing, unreadable, containing `..`, or reached through a link: `cannot inspect 'PATH'`.

Every failure to load or validate a source is `failed importing 'PATH': REASON`. The shared diagnostic writer cuts a line at 512 bytes, so tests that compare whole messages need short paths.

### Import refusals from the catalog

| Case | stderr |
| --- | --- |
| Two sources with one ID, or an existing ID without `--overwrite` | `workflow 'ID' already exists` |
| Foreign or claimed row, with or without `--overwrite` | `ownership conflict: workflow 'ID' is not user-owned` |
| Deleted ID | `workflow 'ID' was deleted and cannot be imported` |
| More than 8 sources | `workflow import accepts at most 8 workflows in one batch` |
| More than 4 MiB in total | `workflow import accepts at most 4 MiB in one batch` |
| Commit result unknown | `commit outcome unknown; run noko workflow list before retrying` |

### Differences from Rust, all refused explicitly

* The catalog stores one self-contained JSON document per workflow. YAML and TOML are refused with `only JSON workflow definitions are supported`. A bundle holding anything besides `workflow.json` is refused with `the catalog cannot store 'NAME'`. Content is never dropped silently.
* Rust had no batch limit. Eight items and 4 MiB are the existing catalog limits. Splitting a larger batch would lose atomicity.
* Rust deleted the row, so a deleted ID could be imported again. Odin keeps a tombstone, and `workflow register` already refuses it.
* `..` and symbolic links are refused in every path, as for `workflow update` and `definition export`. On macOS this includes `/tmp` and `/var`. Use `/private/tmp`.

## 4. Invariants

1. **All or nothing.** An import publishes every entry or none. This holds for refusals, validation errors and process death at any point.
2. **No implicit replacement.** Without `--overwrite` no existing head changes.
3. **Ownership.** No flag lets an import touch a foreign, claimed or deleted row.
4. **Recoverable.** An overwrite appends a revision. The previous one stays in `workflow versions` and works with `workflow restore`. The activation state is kept.
5. **Decision under the lock.** Facts are read and judged inside the write transaction that publishes.
6. **No escape.** Import opens each path component without following links. Export never writes through a link or inside a catalog directory.
7. **Whole files.** An export target holds its old state or the complete new content, never a part.
8. **Exports are read-only** for the catalog.

`--file` replaces an existing regular file without a flag, as in Rust. The replacement is atomic. `--dir` never replaces: an existing `workflow.json` is refused.

## 5. Package boundaries and API

Three owners, no new package.

### `odin/workflowcli` (pure)

Grammar and formatting join the sibling verbs because they share the flag table, record rules and private JSON writer. The package still imports only `core`.

In `workflowcli.odin`: add `Import` and `Export` to `Verb`; `File`, `Dir` and `Overwrite` to `Flag`; and these fields to `Request`:

```odin
paths:              []string, // import only, owned by the parse allocator
file, dir:          string,
has_file, has_dir:  bool,
overwrite:          bool,
```

New file `transfer.odin`:

```odin
// Facts of one entry, read under the writer lock.
Import_Facts :: struct {repeated, present, live, user_owned, claimed: bool}

// The zero value refuses.
Import_Outcome :: enum u8 {Repeated, Ownership, Deleted, Exists, Create, Overwrite}

import_outcome   :: proc "contextless" (f: Import_Facts, overwrite: bool) -> Import_Outcome
import_publishes :: proc "contextless" (o: Import_Outcome) -> bool

// The first refusal, or admitted. A repeated ID anywhere is reported before any
// other refusal, as in Rust. An empty batch is not admitted and has at = -1.
import_plan :: proc "contextless" (facts: []Import_Facts, overwrite: bool) -> (outcome: Import_Outcome, at: int, admitted: bool)

Import_Name :: enum u8 {Ignored, Json, Unsupported}
import_name :: proc "contextless" (name: string) -> Import_Name // ".json" alone has no extension

Imported :: struct {id, digest: string, revision: i64}
format_imported      :: proc(items: []Imported, output: Output, a: mem.Allocator) -> string
format_exported_path :: proc(id, path: string, directory: bool, output: Output, a: mem.Allocator) -> string
// text has no final newline. scratch should be an arena.
render_definition    :: proc(source: string, compact: bool, scratch, a: mem.Allocator) -> (text: string, ok: bool)
format_exported      :: proc(id, source: string, output: Output, compact: bool, scratch, a: mem.Allocator) -> (result: string, ok: bool)
```

`import_outcome` tests in this order: repeated, absent (`Create`), not owned or claimed, not live, no overwrite, else `Overwrite`.

### `odin/catalog` (transaction)

New file `import_batch_darwin.odin`. It imports `workflowcli` for the decision, just as `definition_cli_darwin.odin` imports `definitioncli`.

```odin
IMPORT_REASON :: "workflow import"

// Borrowed for the call.
Import_Entry   :: struct { id: string, bytes: []u8 }
Import_Record  :: struct { sequence: i64, revision: Digest }
Import_Refusal :: struct { at: int, outcome: wcli.Import_Outcome, refused: bool }

// records has one slot per entry in input order. It is written only after a
// confirmed commit. A refusal or an error other than Unknown changes nothing.
import_batch :: proc(o: ^Owner, caller: Caller, entries: []Import_Entry, overwrite: bool, records: []Import_Record, a: mem.Allocator) -> (refusal: Import_Refusal, err: Error)
```

`catalog.apply` cannot serve this. It admits several items only for `.Import`, and `query_receipt` rejects a receipt with mixed kinds. The store format does not need to change: one SQLite transaction holds one `.Import` receipt for all new workflows and one `.Update` receipt per overwrite, each with its own commit number. `trim_after_publication` already puts two commits in one transaction.

### `odin/cmd/noko` (host)

New file `workflow_transfer_darwin.odin` owns source discovery, file placement, messages and exit codes:

```odin
workflow_import_run :: proc(request: workflowcli.Request, a: mem.Allocator) -> int
workflow_export_run :: proc(request: workflowcli.Request, a: mem.Allocator) -> int
```

No change to `odin/adapter`, `odin/agentpolicy`, `odin/flowplan`, `odin/flowrun`, `odin/runhost`, `odin/approot` or `odin/localconfig` is needed.

## 6. Ownership and failure paths

* The host arena of `workflow_cli_main` owns paths, bytes and output. `import_batch` owns its prepared revisions and receipts and releases them on every path. Descriptors are closed with `defer`.
* **Order for import:** parse, discover, read, compile every candidate, open the catalog, `import_batch`, close, print. A bad source therefore never opens the store.
* **Order for export:** parse, open, read, close, render, place, print. Keep the root descriptors until placement ends, because the inside-the-catalog check compares their identities.
* A source replaced by a link between discovery and reading is refused, because `workflow_cli_load` walks again without following links.
* **Death during import:** SQLite rolls back on the next open. After a commit whose output was lost, a retry without `--overwrite` reports `already exists`, as in Rust.
* **Death during export:** at most a `.noko-export-<hex>` file and empty new directories remain. The target is untouched. A retry uses a new name and succeeds. Leftovers are never swept.
* If publication succeeds but stdout fails, exit 1. The published state stays.

## 7. What Lean and Quint establish

The batch rule is a small decision over several rows, and its atomicity is the main risk. Both tools apply. Paths, JSON and SQLite are covered by native and process tests.

**Lean**, `odin/workflowcli/proofs/WorkflowTransfer.lean`, namespace `WorkflowTransfer`, exactly five theorems. `plan` returns the first refusal and `publish` applies a batch to a store of heads.

1. `admitted_iff`: a batch is admitted if and only if it is non-empty and every entry publishes.
2. `refused_changes_nothing`: a refused batch returns the same store.
3. `admitted_publishes_every_entry`: the number of publications equals the number of entries.
4. `without_overwrite_only_absent`: admitted without overwrite implies every entry was absent.
5. `never_touches_protected`: an admitted entry that is present is live, user-owned and unclaimed, for both values of overwrite.

**Quint**, `odin/workflowcli/transfer.qnt`, module `workflow_transfer`. State is two IDs, `alpha` and `beta`, each with `present`, `live`, `claimed`, `revision`, plus an observed event (`op`, `batch`, `overwrite`, `crash`, `outcome`, `at`). Actions are `importBatch(batch, overwrite, crash)`, `deleteEntry` and `claimEntry`. Batches are `[alpha]`, `[beta]`, `[alpha, beta]` and `[alpha, alpha]`. With `crash`, an admitted batch records `Interrupted` and leaves the entries unchanged. A refused batch keeps its refusal outcome.

Invariant `safe`: the entries differ from the previous ones only after `Admitted`; then every batch member advanced by exactly one revision; claimed and deleted rows never advance by import. Keep the previous entries in a second variable.

Witnesses, exactly six: `create_run`, `overwrite_run`, `mixed_run` (one new, one overwritten), `refusal_atomic_run` (`[alpha, beta]` with `beta` present and no overwrite), `interrupted_run` (crash, then the same batch succeeds), `protected_run` (repeat, claimed, deleted).

`tests/operator_gaps/replay` replays traces through `workflowcli.parse` and `workflowcli.import_plan` and compares outcome, index and both entries after every step. The model does not prove SQLite atomicity. The interruption test does.

## 8. Files

Add:

* `odin/workflowcli/transfer.odin`, `odin/workflowcli/transfer.qnt`, `odin/workflowcli/proofs/WorkflowTransfer.lean`
* `odin/catalog/import_batch_darwin.odin`, `odin/catalog/import_batch_darwin_test.odin`
* `odin/cmd/noko/workflow_transfer_darwin.odin`
* `tests/operator_gaps/check.py`, `tests/operator_gaps/unit/transfer_test.odin`, `tests/operator_gaps/replay/main.odin`

Change:

* `odin/workflowcli/workflowcli.odin`: verbs, flags, fields, parsing
* `odin/cmd/noko/workflow_cli_darwin.odin`: route the two verbs, share two helpers
* `odin/cmd/noko/definition_cli_darwin.odin`: visibility of three helpers only
* `odin/cmd/noko/main.odin`: comments only
* `mise.toml`: the new task and one entry in `[tasks.test]`

Do not add tests inside `odin/workflowcli`. The gate `verify:legacy-workflowcli` requires exactly six there. The new unit tests use the public API from `tests/operator_gaps/unit`.

## 9. Acceptance tests

Expected values are written in the tests by hand or computed in Python from the input. They never come from a second run of the product.

**Unit, `tests/operator_gaps/unit`, exactly 5 tests, `-o:none` and `-o:speed`**

1. `transfer_grammar_reads_every_option`
2. `transfer_grammar_refuses_other_shapes`: every usage row of section 3, `--overwrite` on export, `--compact` and `--scope` on import, `--output table` on both, and every removed flag on both.
3. `import_outcome_covers_every_fact`: all 64 combinations against a table written as nested conditions in the test.
4. `import_plan_reports_the_first_refusal`: includes a repeat at the end that wins over an earlier `Exists`, and the empty batch.
5. `transfer_output_is_exact`: literal strings for every row of the output table, an ID and a path that need JSON escaping, and `import_name` for `a.json`, `a.JSON`, `a.yml`, `.json`, `a`, `a.txt`.

**Catalog, exactly 3 named tests in `import_batch_darwin_test.odin`, both modes**

1. `import_batch_mixes_new_and_overwritten_atomically`: sequences are 1 and 2 in input order, digests equal SHA-256 of the bytes, and everything reads back after close and reopen.
2. `import_batch_refusals_write_nothing`: exists, repeated, claimed, not owned, deleted, invalid candidate in last position, missing `author`. Compare high water, history count and heads before and after.
3. `import_batch_allocation_failure_writes_nothing`: fail each allocation in turn, following `definition_allocation_failure_writes_nothing`.

**Process, `tests/operator_gaps/check.py`, on a debug build and on `.raven/bin/noko`**

Use the `Fixture` of `tests/definition_edits/check.py`, which passes catalog directories as descriptors, and its `state()` for whole-store comparison.

1. *Export.* Text equals `json.dumps(json.loads(a), indent=2, sort_keys=True, ensure_ascii=False)` plus a newline. `--compact` equals the same with `separators=(",", ":")`. `--file` creates missing parents and writes that text without the newline, mode 0600. Repeating it replaces the file and keeps a mode of 0640 set in between. `--dir` creates a 0700 directory holding only `workflow.json`. Repeating it exits 1 and changes nothing. All JSON replies are compared as literal bytes. A deactivated workflow exports. `state()` never changes.
2. *Round trip.* Export two workflows with `--dir`, import both into a second empty catalog in one call, and compare each `show` with the first catalog. Revisions are 1 and digests equal the SHA-256 of the exported files.
3. *Import sources.* One file, a bundle, a directory holding a bundle, a `.json` file and an ignored `notes.txt`, and all of them in one call. The order is argument order, then name order.
4. *Overwrite and recovery.* A second import without the flag is refused with an unchanged store. With the flag the revision is 2, `versions` lists two entries and `restore ID 1 --yes` brings back the first content. A deactivated workflow stays deactivated.
5. *Atomic refusal.* For each of these, a valid new workflow comes first and the bad one last. Exit 1, empty stdout, the exact message, and an unchanged `state()`: existing ID, repeated ID, claimed row, not-owned row, deleted ID, invalid JSON, valid JSON that is not a workflow, `.yaml`, a bundle with an extra file, nine sources, more than 4 MiB.
6. *Path safety.* A link as argument, a link as parent directory, a link inside a scanned directory, `workflow.json` as a link, `..`, and a FIFO are refused on import. The FIFO must not block. On export, a target that is a link, a parent that is a link, `..`, a target directory of mode 0755, and any path inside the store or config directory are refused. A sentinel file behind each link keeps its bytes.
7. *Interruption and reopen.* Build with `-define:NOKO_CATALOG_DURABILITY_PROBE=true`. Import two new workflows and one overwrite. Kill the process with SIGKILL at `apply-before-begin-v1`, `apply-between-items-v1`, `import-between-parts-v1`, `apply-before-commit-v1` and `apply-after-commit-v1`, using the pipe protocol of `odin/catalog/check_commit.py`. Reopen twice with the normal binary. For the first four the store equals the old state and the same import then succeeds. For the last, all three are present. An uninterrupted control run must change the store.
8. *Export failure.* With the parent directory at mode 0500, exit 1 and the old target bytes stay. A stale `.noko-export-` file does not block a retry and is not removed.
9. *Closed stdout* gives exit 1 for both verbs.
10. *Usage.* Every usage case exits 2 with no catalog configured and creates no file.
11. *Existing operations.* Run `tests/session_commands/journeys.py` on `.raven/bin/noko`. Check that `specialist execute --help` and `specialist serve --help` exit 0 and that `specialist serve` without `--once` prints `serve requires --once`. This is only a routing probe. `verify:legacy-workflowcli` and `verify:specialist-lifecycle` own the real evidence.

**Mutation controls.** Each edits a private copy of `odin/workflowcli`, must match exactly one site, must compile, and must make the replay print `STATE_MISMATCH` with exit 1 on the named witness.

| Mutant | Edit in `transfer.odin` | Witness |
| --- | --- | --- |
| `overwrite` | the test for missing `--overwrite` never fires | `refusal_atomic_run` |
| `claim` | `claimed` is ignored | `protected_run` |
| `repeat` | the repeated test never fires | `protected_run` |
| `first` | `import_plan` looks at the first entry only | `refusal_atomic_run` |

## 10. The mise task

Append this at the end of `mise.toml`, and add `"verify:operator-gaps"` as the last element of `depends` in `[tasks.test]`.

```toml
[tasks."verify:operator-gaps"]
description = "Verify the direct workflow import and export commands: boundaries, Lean batch rule, Quint witnesses with production replay and source mutants, checked and speed tests, interrupted imports, and real CLI processes over private catalogs"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:noko"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
root=$(python3 -B scripts/odin_paths.py)
scratch=$(mktemp -d "$root/run.XXXXXXXX")
trap 'chmod -R u+rwx "$scratch"; rm -rf "$scratch"' EXIT
# HOME stays for the pinned tool caches. Every product child gets its own HOME.
export TMPDIR="$scratch" TMP="$scratch" TEMP="$scratch"
python -B tests/operator_gaps/check.py .raven/bin/noko
'''
```

## 11. Implementation instructions

1. **Grammar.** In `odin/workflowcli/workflowcli.odin` add the verbs, flags and fields of section 5. Names are `import`, `export`, `file`, `dir`, `overwrite`. `VERB_FLAGS`: import takes `{.Overwrite, .Output}`, export takes `{.File, .Dir, .Compact, .Scope, .Output}`. Handle `.Overwrite` beside `.Compact` as a switch without a value. For import, append each positional to a `[dynamic]string` made with `a` and skip `positional_limit`. In the final switch add the missing-path, missing-ID and combined-destination errors. Update the comment on `claims`. Keep exactly one `if removed_flag(name) {` in the file, because an existing mutant selects it.
2. **Pure rules.** Write `transfer.odin` with the API of section 5. Build output with the package's `read_document`, `write_value` and `write_string`. `render_definition` rejects a source that is not JSON.
3. **Unit tests.** Write `tests/operator_gaps/unit` and run it. Then run `odin test odin/workflowcli` and confirm it still reports six tests.
4. **Lean and Quint.** Write the proof, the model and the replay. Follow `odin/workflowcli/proofs/WorkflowCli.lean`, `workflowcli.qnt` and `tests/workflow_cli/replay/main.odin`. Use no `sorry`, `admit`, new axiom or `native_decide`.
5. **Catalog.** Write `import_batch` in `odin/catalog/import_batch_darwin.odin`:
   1. Return `.Invalid_Input` for a nil or quarantined owner, 0 or more than 8 entries, a different `records` length, an invalid ID, or bytes over the item or total limit. Return `.Unauthorized` without a valid principal or `author`.
   2. Set up the guard and check the file identity exactly as `apply` does. Call `_ = durability_fault("apply-before-begin-v1")`, because `apply` raises that point itself and the shared helpers do not. Then `BEGIN IMMEDIATE` with the same deferred rollback, then `sql_check_authority` and `check_layout`.
   3. Call `query_head` per entry, fill `Import_Facts` (`repeated` when an earlier entry has the same ID), and call `workflowcli.import_plan`. If refused, return the refusal. The deferred rollback ends the transaction.
   4. Order the entries as creates, then overwrites, keeping input order within each group. Remember the original indexes.
   5. `load_limits(o.db, len(entries), creates)`. Return `.Full` if `high_water > max(i64) - 8`.
   6. Prepare every part before publishing any. Creates are one `.Import` change with zero `expected` and `first_ordinal = max_ordinal + 1`. Each overwrite is one `.Update` change with `expected = head.key`. Pass matching subslices of one `[8]Prepared_Revision`, initialised with `fence = -1`, to `prepare_change`. Release the whole array once with `defer`.
   7. For each part make a random request ID with `arc4random_buf`, then `change_fingerprint`, `receipt_from_heads` with the next commit number, and `publish_prepared` with the current high water. Then increase the high water by one. Release each receipt. After each part but the last, call `_ = durability_fault("import-between-parts-v1")`.
   8. `commit_publication` once. Only on `.None` copy `head.key.sequence` and `revision` into `records` at the original indexes.
   9. Write the three tests. Reuse the fixture pattern of `registry_darwin_test.odin`.
6. **Share helpers.** In `definition_cli_darwin.odin` change `is_catalog_directory`, `write_new_file` and the foreign block with `dc_renameatx` from file-private to package-private. Change nothing else there. In `workflow_cli_darwin.odin` rename `say` to `workflow_cli_say` and `digest_text` to `workflow_cli_digest_text`, and make both package-private.
7. **Import host.** In `workflow_transfer_darwin.odin` implement section 3 in the order of section 6.
   1. Resolve each argument with `definition_cli_path`. Open its parent component by component from `/` with `NOFOLLOW`, and classify the leaf with `fstatat` and `SYMLINK_NOFOLLOW`. Never open the leaf before it is known to be a regular file or directory.
   2. Read names with `fdopendir` on a fresh descriptor, clone them and sort by bytes. Stop as soon as more than 8 sources are found.
   3. In a bundle, refuse any entry other than `workflow.json`. Do this for scanned child bundles too.
   4. Refuse an `Unsupported` name before reading. Load with `workflow_cli_load`; the reason on failure is `cannot read input file`. Check the 4 MiB total.
   5. Take the ID from `workflowcli.definition_facts`; the reason is `invalid workflow definition` if it fails or the ID is empty. Compile with `catalog.compile_candidate(id, bytes, ph.definition_caps(), context.allocator)`; the reason is `workflow validation failed: %v` with the diagnostic code. Release the plan.
   6. Open with `catalog_read_root` and `catalog.open(root, .Existing, ...)`, with caller `{principal = "local", author = true}` from `workflow_cli_caller`. Map refusals to the messages of section 3, `.Unknown` to its own message and every other error through `catalog_exit`.
   7. Close the owner and check it, as `workflow_cli_main` does, before printing.
8. **Export host.** Same file.
   1. Read with `catalog.registry_detail(..., with_source = true)` and judge with `workflowcli.decide_show`, as `run_show` does. Close the owner and check it.
   2. Write one directory walker from `/` with `NOFOLLOW`. It creates missing components with mode 0700 and refuses any component for which `is_catalog_directory` holds. Its failure message is `invalid export destination`.
   3. For `--dir` the walked directory is DIR and the leaf is `workflow.json`. The directory must belong to the effective user with no group or other permission bits, else `export directory must be private`. For `--file` the walked directory is the parent.
   4. Check the leaf with `fstatat` and `SYMLINK_NOFOLLOW`. `--dir`: any existing leaf gives `export destination already exists`. `--file`: an existing leaf that is not a regular file gives `unsafe export target`.
   5. Write `.noko-export-<16 hex>` in that directory with `write_new_file`. If a regular file is being replaced, apply its permission bits with `fchmodat`. Publish with `dc_renameatx`: `RENAME_EXCL` (0x4) when the leaf was absent, flags 0 when replacing. `fsync` the directory. If the rename fails, unlink the temporary file and report `export publication failed`.
9. **Route.** In `workflow_cli_main`, right after a successful parse, return `workflow_import_run` or `workflow_export_run` for the new verbs. Give `workflow_cli_caller` the rights: import `author` only, without `read`; export `read` and `source`. Make the remaining exhaustive switch compile without a default case. No new branch in `main.odin` is needed, because `workflowcli.claims` already routes there. Update the comment above that route, and correct the stale specialist comment to say that submit, status, cancel, smoke, reconcile, execute and serve are handled there.
10. **Gate.** Write `tests/operator_gaps/check.py` with these stages, and stop at the first failure with the complete log path.
    1. Boundaries: `odin/workflowcli` forbids `odin/catalog`, `odin/cmd` and `vendor`. `odin/catalog` requires `odin/workflowcli` and forbids `odin/cmd` and `odin/runhost`. The replay requires `odin/workflowcli` and forbids `odin/catalog` and `odin/cmd`.
    2. Lean through the `lean` helper of `tests/definition_edits/check.py`, with a count of 5.
    3. Unit and catalog tests with exact counts, one test thread and fatal bad memory.
    4. Quint check, witnesses, `safe` with 1000 samples and seed 12345, replay, mutants. Follow `model` and `mutants` in `tests/workflow_cli/check.py`.
    5. A debug build and a probe build of `odin/cmd/noko`, both `-o:none -vet -vet-packages:main,workflowcli`. The speed binary is the argument. Do not build it again.
    6. The process cases of section 9.
11. **Task.** Add the task of section 10 and its entry in `[tasks.test]`.
12. **Run**, each in the foreground with its log kept: `build:noko`, `verify:operator-gaps`, `verify:legacy-workflowcli`, `verify:workflow-definition-cli`, `verify:workflow-library`, `verify:session-command-parity`, `verify:packages`, and `verify:specialist-catalog`. All must exit 0, the last one after the harness repair in section 1. Also run `verify:specialist-lifecycle` after the same repair. Record results in the notes directory.

## 12. Left open

* **Multi-file bundles, node payload files, assets, YAML and TOML.** The catalog has no asset or payload rows. This needs a store format change and its own design.
* **Importing a deleted ID.** Reviving a tombstone changes the reviewed head transition rule in `odin/catalog/decision.odin`. `workflow catalog restore` remains the recovery path.
* **Batches over 8 items or 4 MiB.** Same limits as every catalog publication.
* **Package provenance.** Explicit `--scope user|project` finds nothing, as for `workflow show`.
* **Specialist serve without `--once`, Matrix delivery and Wrike.** Already declared open in [noko-legacy-specialist-compatibility.md](noko-legacy-specialist-compatibility.md). The first two would need continuous supervision and a transport.
* **A default catalog root.** Without `NOKO_CATALOG_CONFIG` and `NOKO_CATALOG_STORE` both verbs print `catalog root unavailable`, like their siblings. The default root belongs to the `odin/approot` slice.
* **`workflow --help`** still describes only `inspect`. It is owned by `flowgraph` and unrelated to these two verbs.
