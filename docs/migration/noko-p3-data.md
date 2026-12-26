# Repairs of the data, record and store gates (noko-p3-data)

Base: `3fc3e23ab0adf99cef45fad5eec22156800fc407`, branch `integration/noko-p3-data`.
Reference logs: `notes/noko-phase3/run1/verify_*.log` of the maintenance run.

Two phases were written without building. This slice settles the gates that failed in the
first full run on stores, records, definitions, web reads and work packages. Each failure
below has one verdict: PRODUCT (the shipped code is wrong) or CHECK (the check is wrong).

Every repair was tried in a private copy before this text was written. "Passed in the copy"
means exactly that. It does not replace the gate run in this checkout.

## Current gap

Line numbers are those of the base commit.

| # | Gate | Verdict | Cause | Evidence | Commit |
| --- | --- | --- | --- | --- | --- |
| 1 | memory-retention | PRODUCT, and check order | A writer that stops before its first sync leaves a journal whose header is zero. SQLite does not call it hot, so `get` leaves it, and every strict read-only open answers "locked" for ever. | `odin/memory/store/store_darwin.odin:151-272`; `noko-memory-retention.md:191-193` says a write open such as `get` settles it; `tests/memory_retention/cli_check.py:336-355,585-597` | a89b738 |
| 2a | task-reconcile | CHECK | The fixture session is dated 2020 while the test clock is second 200 of 1970. The product refuses a session from the future by design. | `local_darwin_test.odin:19`; `reconcile_darwin.odin:340` | a89b738 |
| 2b | task-command-parity | PRODUCT | Only the CLI wrapper recovers a fenced owner. The package operation `decide_task` does not. | `tasks_darwin.odin:171-242`; `decide_darwin.odin:138`; `tests/task_command/GAPS.md:63-70`; `noko-task-command-parity.md:88-98,340-347` | a89b738 |
| 3 | service-records | PRODUCT | A query over 7,200,016 bytes needs 14,400,016 counted steps. One step at a time takes longer than the 5.0 s client limit. | `odin/records/pattern.odin:211-222`; `odin/records/client/link_darwin.odin:38` | a89b738 |
| 4a | graphql-definition-contracts | CHECK | The test sends two operations with one root field each. The engine charges root fields over the whole document and the schema allows one. | `memoryhost/contract_test.odin:427`; `vendor/odin-graphql/graphql/plan.odin:485`; `definitiongraphql/schema.odin:191`; `noko-graphql-definition-contracts.md:16,76,85` | a89b738 |
| 4b | graphql-definition-contracts | PRODUCT | A refused allocation is not noticed. An unchecked `make` crashes, and string builders drop bytes in silence. One refused allocation published the name `wo` instead of `two`. | `execute.odin:144,190,229,498,543,547,564`; `json.odin:419` | a89b738 |
| 5 | workflow-library | CHECK | The historical route cases run ordinary binaries. Only a reader built from the reader tree knows the synthetic earlier value. | `tests/workflow_library/check.py:214-224`; `process.py:452-500` | 38d715a |
| 6 | web-console-reads | CHECK, twice | `ifRevision` is sent as a number, the contract is a decimal string. POST without an origin on the instance write routes now answers 403, not 404. | `tests/web_reads/cli.py:126,399-404`; `noko-instance-public-compatibility.md:33`; `noko-web-instance-actions.md:57-61`; `tests/web_actions/http.py:660-662` | a89b738 |
| 7 | instance-graphql-legacy | CHECK (place) and PRODUCT (silent error) | The fixture lies below a folder that others can write. The product refuses it rightly but `catalog init` exits 1 with no message. | `tests/instance_graphql_legacy/check.py:141`; `odin/cmd/noko/catalog_darwin.odin:83-84` | a89b738 |
| 8 | web-auth-accounts | PRODUCT, and a check it depends on | Login with an unknown credential answers "missing", which tells accounts apart. The stub in `adapters_test.py` has no `drain`. | `odin/webauth/local/service_darwin.odin:297-298` against `:257,306`; `noko-legacy-web-auth-accounts.md:118-120,203`; `tests/adapters_test.py:2251`; `tests/graphql_models/check.py:333` | a89b738, 541cb37 |
| 9 | state-steps | CHECK | Routine id `r` is no valid id, so the answer is `config` before a store is looked at. | `host_darwin_test.odin:151`; `tests/state_steps/check.py:329-330`; `odin/routine/routine.odin:159` | 7b2e026 |
| 10 | web-settings, storage-compact | CHECK (place) | Same place rule as 7. | `tests/web_settings/check.py:95`; `odin/storagecompact/check.py:70,126` | a89b738 |
| 11 | package-store-sync | CHECK | `fixture_destroy` runs in a `defer` placed before the test sets its arena. Odin runs a deferred call with the context at that statement, so cleanup leaks into the test allocator. | `odin/pkgstore/local/faults_darwin_test.odin:97,1046` | 0b1a563 |
| 12 | board-links | CHECK | The replay program refuses a minimized trace that holds only the initial state. | `tests/boardlinks/replay/main.odin:334` | a89b738 |
| 13a | definition-edits | CHECK | Parameter `field` of `mutate` clashes with the input named `field`. | `tests/definition_edits/check.py:716,795,814` | a89b738 |
| 13b | definition-history | CHECK | Six present tests are missing from the pinned list. | `tests/definition_history/check.py:40-45` | aa8a633 |
| 13c | knowledge-operations | CHECK | The scan for `getenv` reads test files too. | `tests/knowledge_operations/check.py:91` | a89b738 |
| 13d | graphql-public-sessions | CHECK | Two present tests are missing from the pinned list. | `tests/graphql_public_sessions/check.py:53-55` | a89b738 |
| 13e | work-tree | CHECK, four faults | Three new phases are missing in the replay switch. The replay leaks its link lists. The step rule of 12. Two journey lines expect the wrong refusal. | `odin/workboard/treereplay/main.odin:334-399`; `tests/worktree/check.py:309,326`; `noko-work-tree.md:78` | a89b738, 062a912 |
| 13f | work-deliverables | PRODUCT twice, CHECK the rest | See the next table. | | a89b738, 062a912 |

`web-instance-actions`, `graphql-public-console` and `definition-edits` "drain" lines need no
work: the first two pass on the base commit, and the lines are output of scripted controls
(`tests/definition_edits/check.py:495,634`).

### work-deliverables in the order the gate meets them

| # | Verdict | Fault | Place |
| --- | --- | --- | --- |
| 1 | CHECK | A boundary option is dropped without its value | `tests/workdeliverables/check.py:61` |
| 2 | CHECK | Braces in format strings are not doubled | `deliverables_test.odin:28,30`; `consumer/main.odin:177`; `model/main.odin:192` |
| 3 | CHECK | Two leaks in a test | `deliverables_test.odin:102` |
| 4 | CHECK | The valid document has an empty `instance`. The design and the Rust reference (`workstore/deliverable.rs` at `a7ad603^`) refuse it | `deliverables_test.odin:10` |
| 5 | CHECK | The consumer reads the reason after the release cleared it | `consumer/main.odin:192-196` |
| 6 | CHECK | Replay: missing phases, a leaked builder, a bound of 8 while the witness uses 9, and rejected actions that hide a field divergence | `model/main.odin:54,85,205-229,304,354` |
| 7 | **PRODUCT** | `verify` leaks the row of a retired parent: it returns before the deferred release | `store_darwin.odin:594-598` |
| 8 | **PRODUCT** | After a rolled back first record the file has no page, and every read answers `corrupt`. The design says a proven rollback leaves no row and missing storage is an empty list | `conn_darwin.odin:191-193` |
| 9 | CHECK | Mutant trees lack two packages, and `safe` cannot see the mutant `retired-served` | `model/check.py:155-195` |
| 10 | CHECK | Three wrong expectations: a list with `--write` is a usage error, a fence is `stale_task` after acceptance, and a board edit may leave the sibling store in place | `processes/check.py:83-92,193,200`; `workhandover/processes/check.py:302-305` |

## User journey

1. A memory writer is killed at any point. The person runs `noko memory get`. It shows the last
   committed value and the next `query` or `gc --dry-run` works again.
2. A person rejects or reruns a task whose owner was fenced, through the CLI or through any other
   host of the package. Both record the decision and the recovery together, or neither.
3. A person searches 7 MB of service records. The answer arrives inside the client limit with the
   same matches and the same counted work as before.
4. A definition is edited while memory is short. The person gets a plain failure. The store never
   holds a shortened document.
5. A person points the catalog at an unsafe folder and reads one line that says why.
6. A stranger who tries to log in learns nothing about which accounts exist.
7. A first deliverable is rolled back. A list is empty and the next record succeeds.

## Invariants

- I1. A plain memory read never removes the journal of a live writer and never waits for it.
- I2. After a plain memory read with no writer alive, no journal remains.
- I3. Strict read-only operations write nothing. They stay busy while any journal exists.
- I4. A refused decision leaves the task, attempt and lease rows as they were.
- I5. Accept never recovers a fenced owner.
- I6. A record query visits, charges and polls exactly the same steps as before. The client limit
  of 5,000 ms and the transition limit do not change.
- I7. No definition document reaches the store and no answer is given once an allocation of that
  request was refused.
- I8. Every catalog command that ends without an answer prints one fixed line. It names no path.
- I9. Unknown credential, wrong assertion and disabled account give one answer at login.
- I10. A deliverable store without a committed transaction is missing storage. A file with a page
  but no valid format stays corrupt.
- I11. Every row returned to `verify` is released once on every path.
- I12. The private folder rule of stores is unchanged. Only the place of fixtures changes.
- I13. A full replay reports at least one applied step.

## Package boundaries and public API

No package gains a dependency. No migration, wire format or exit code changes. No vendor file changes.

| Package | Change of the exact API |
| --- | --- |
| `odin/memory/store` | none; new private `settle_journal(c: ^Conn) -> Error` |
| `odin/records` | none; new private `skip_dead(alt, first, text, pos, after_lf, r, run) -> (n: int, stop: Reason)` |
| `odin/definitiongraphql` | `Request` gains `refused: bool`, set only by the package; hosts leave it zero. Private `Watch`, `watch_allocate`, `single`, `probe_value` |
| `odin/taskreconcile/local` | `decide_task` keeps its signature and now recovers. `decide_recovering` is removed. Its only caller is `odin/cmd/noko` |
| `odin/cmd/noko` | `catalog_cli_acquire(need, unavailable := CATALOG_ROOT_REFUSED)`; new constant `CATALOG_ROOT_REFUSED` |
| `odin/webauth/local`, `odin/workdeliverables/store` | none |

Text of the new lines, all on standard error with exit 1:

```text
noko: catalog unavailable: its folders must be private and reachable only through private folders
noko: catalog input folder unavailable
noko: catalog input too large
noko: catalog answer could not be written
noko: catalog definition was deleted
noko: events: catalog unavailable
```

`catalog_cli_root` itself stays silent, because `default_run`, `direct_run`, `workflow_cli`,
`workflow_register` and `events_dispatch` already print their own line. Printing there would
say it twice.

## Ownership and failure paths

- `settle_journal` runs after the connection settings and before `BEGIN`. It acts only on a
  regular file with mode 0600, one link and our own user. It asks SQLite to leave the persistent
  journal mode. SQLite then recovers a hot journal or deletes the cold one under its write lock.
  If a live writer holds the lock, SQLite leaves the file and the read goes on. Any error closes
  the connection as every other error of `open_conn` does.
- `decide_task` recovers inside its own `Writer` transaction, after the cancellation count is
  read. Every refusal returns before `writer_commit`, and `writer_end` rolls back.
- `skip_dead` skips ASCII bytes only, never a line feed, and only while no state lives. It polls
  and charges before each step, so a cancel or a limit stops at the same step as before.
- `Watch` lives in the frame of `resolve`. The arena of the caller owns all memory. No returned
  value keeps the allocator. `publish` checks the flag before it calls the store. `admit` checks
  it inside the store's gate, before commit. A flag set after a commit turns the answer into a
  failure although the version exists. The error maps to the present `.Failed`, as for any other
  lost answer, and the expected version makes a retry safe.
- `verify` defers `row_release` right after the read reported no error. Releasing an empty row
  does nothing.
- `open_conn` of deliverables closes the connection itself whenever it returns `found = false`,
  through its present deferred call. Callers do nothing new.
- The replay programs own their model lists in an arena or a builder that `cleanup` destroys.

## Lean and Quint

No new theorem or model is needed. The arithmetic of step counting is compared directly against
the reference matcher in `query_test.odin`. Existing proofs and models stay as they are. This
slice edits no `.lean` and no `.qnt` file, because `noko-p3-proofs` owns them.

The stronger invariant for the deliverables model is written in `model/check.py`. It says that
every served row belongs to the current attempt and head. The unchanged model holds it on all
seeds, and the mutant `retired-served` breaks it at seed 1. Folding it into `safe` is left to the
owner of the model.

## Acceptance

Each expectation comes from the named design or from plain counting, not from the new code.

| # | Test | Expected |
| --- | --- | --- |
| A1 | `plain_read_settles_a_cold_journal` (new) | 512 zero bytes as journal: dry run is `Busy` and leaves the file; `get` gives the value; file gone; dry run works |
| A2 | `paused_writer_excludes_collection_and_collection_excludes_writers` (extended) | `get` beside a live writer gives the committed `v`, and the journal still exists |
| A3 | `cli_check.py` after a killed rebuild and a killed collection | BUSY and an untouched store first, then `get`, then no journal; query is STALE; three blobs remain |
| A4 | `run_store_closes_cancellation_and_recovers_fenced_owners` (present) | passes through `decide_task` |
| A5 | service-records process case (present) | 14,400,016 steps as before, answered inside 5 s |
| A6 | two-operation document | the exact `RESOURCE_LIMIT` / `root_fields` reply |
| A7 | one named operation with variable and alias; the same with a wrong name | `{"data":{"picked":{"revision":1}}}`; Rejected |
| A8 | `contract_one_refused_allocation_never_shortens_a_document` (new) | for every ordinal: `.Failed`, and a published document, if any, is whole |
| A9 | explicit unsafe catalog root, `init` and `list` | exit 1, empty output, the exact line |
| A10 | login with an unknown credential (present) | same answer as a wrong assertion |
| A11 | empty `instance` in a document deliverable (new case) | `.Invalid` |
| A12 | deliverables replay with a rolled back first record (present witness) | an empty list, no `corrupt` |
| A13 | full replays of boardlinks, worktree, deliverables | `replayed steps: N` with N > 0 |

### Mutation controls

Run each in a scratch copy, never in the checkout. Restore nothing by hand: delete the copy.

| # | Mutation | Must fail | Seen |
| --- | --- | --- | --- |
| C1 | the call of `settle_journal` is disabled | A1: journal still there, dry run `Busy` | yes |
| C2 | `units := 1` in `skip_dead` | `compare()` in `query_test.odin:250`, steps differ for `a` and `a\|a` | yes |
| C3 | the `refused` checks in `resolve`, `admit` and `publish` are removed | A8: ordinal 7 publishes `{"name":"wo",...}` and ordinals 7, 12, 15 still answer | yes |
| C4 | the old unchecked `make` in `object` | `contract_allocation_failure_never_publishes_a_partial_document` crashes | yes, on the base |
| C5 | the `page_count` rule is removed | replay of `uncertain_rollback_run` | yes, before the repair |
| C6 | the release in `verify` moves back | deliverables replay reports a leak | yes, before the repair |
| C7 | the present mutants of board-links, work-tree, deliverables, state-steps and web-instance-actions | each at its named field | yes |

## Files

Production: `odin/memory/store/store_darwin.odin`, `odin/records/pattern.odin`,
`odin/definitiongraphql/execute.odin`, `odin/definitiongraphql/json.odin`,
`odin/taskreconcile/local/decide_darwin.odin`, `odin/taskreconcile/local/tasks_darwin.odin`,
`odin/cmd/noko/task_commands_darwin.odin`, `odin/cmd/noko/catalog_darwin.odin`,
`odin/cmd/noko/default_catalog_darwin.odin`, `odin/cmd/noko/events_agent_child_darwin.odin`,
`odin/webauth/local/service_darwin.odin`, `odin/workdeliverables/store/store_darwin.odin`,
`odin/workdeliverables/store/conn_darwin.odin`.

Tests, replays and gates: every other file in the appendix. No file is added or deleted besides
this document. `tests/private_scratch.py` is the one shared helper for private fixture places. It
already ends with "no private place for fixtures" when it finds none.

## The task verify:memory-retention

It exists and is already in `[tasks.test] depends`. Keep both. Its exact content:

```toml
[tasks."verify:memory-retention"]
description = "Verify R5 memory snapshots, query freshness and explicit retention on Hako SQLite: package boundaries, Lean collection theorem, store and unit tests with fatal bad memory and fault barriers, Quint replay with targeted mutants, external consumer, pause and crash harness and the real debug and speed noko CLIs"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
python -B tests/memory_retention/check.py
'''
```

## Implementation instructions

The appendix holds every change against the base. The same change as an applicable patch is
`docs/migration/patches/noko-p3-data.patch` beside the checkout (SHA-256
`4765f886867f47f985af5c5c8edf1d7a0a0a84ff307e0cd79a47f73715407e78`).
`git apply --check` passed on the base.

1. Read the odin-safety skill and the matching parts of its guide.
2. Confirm that `git rev-parse HEAD` is the base and the tree is clean but for this file.
3. Apply the patch with `git apply`, or make the changes of the appendix by hand if the base moved.
   Do not stage or commit.
4. Review the production files one by one against the invariants. Repair the design if you find a
   fault, and say so in the report.
5. Confirm that `mise.toml` is unchanged and holds the task above.
6. Run C1, C2 and C3 in a scratch copy and keep the logs.
7. Run the gates of this slice, at most two at a time: `verify:task-reconcile`,
   `task-command-parity`, `service-records`, `graphql-definition-contracts`, `workflow-library`,
   `web-console-reads`, `web-instance-actions`, `graphql-public-console`,
   `instance-graphql-legacy`, `web-auth-accounts`, `state-steps`, `web-settings`,
   `storage-compact`, `package-store-sync`, `board-links`, `definition-edits`,
   `definition-history`, `work-deliverables`, `work-tree`, `knowledge-operations`,
   `graphql-public-sessions`, `safety`, `packages`, `memory-retention`.
8. Run `verify:graphql-public-catalog`. See the first open item for its expected state.
9. Run the neighbours of the changed code: `verify:memory-history`, `verify:work-handover` (see
   open item 5), `verify:catalog-lifecycle` and `tests/adapters_test.py`
   with and without `-O`.
10. Run the odin-safety check with `--base 3fc3e23ab0adf99cef45fad5eec22156800fc407`.
11. Report every gate with its exit status and log path. A gate that did not run is not passed.

## State of the evidence

Passed in the private copy with these repairs: every gate of step 7. `packages` was run as its 18
commands, not through `mise`. The checks of web-auth-accounts include `tests/adapters_test.py` in
both modes. Also passed: `tests/memory/check.py`, the catalog lifecycle process check, and the
safety check with 0 findings.

Some gates passed before the last small edits, which touched only tests, comments and catalog
error lines. After those edits these ran again: memory-retention, work-deliverables, work-tree,
board-links, definition-edits, graphql-definition-contracts, instance-graphql-legacy,
web-instance-actions and graphql-public-console.

Failed: `tests/workhandover/check.py`, with the fault of the base (open item 5).

Not run: release mode, `tests/verdicts_test.py`. Of the new catalog
lines, "too large", "could not be written" and "was deleted" were not triggered in a process.

## Open items

1. `graphql-public-catalog` cannot pass here alone. Its first fault is already repaired in the
   base. Four tests still fail: `documents_path_allocation_failures_stop_before_any_effect`,
   `payloads_past_the_reader_limit_are_refused_before_any_effect`,
   `service_reservations_join_every_shipped_route` and
   `service_reserved_covers_every_shipped_top_level_command`. `noko-p3-commands` owns all four.
   Stages behind them have not been seen. Run the gate again after that slice is merged.
2. About 24 other replay programs refuse a trace without steps in the same way. Their gates pass
   today because their minimized traces keep a step. Among them are knowledge_operations,
   sessionhandover, memory, workhandover, cache_maintenance, memory_retention, retrieval, topics
   and workboard. Change them when one is touched.
3. The owner of the deliverables model may move the stronger invariant into `safe`.
4. Many tests carry their own copy of the private folder lookup. They work and stay.
5. `verify:work-handover` fails on the base in its publication program: "every stage name taken got
   None want Busy line 497" (`run1/verify_work-handover.log`). It is outside the task list of this
   slice and its cause was not searched. It stops before the process suite, so the changed helper
   `Board` ran only through the deliverables processes. With no siblings named, its rule is the old one.

## Gekko gaps

None. This slice has no window, drawing or input work.

## Appendix: exact changes

Lines with `+` are added, lines with `-` are removed, lines with `|` are unchanged context.

### `odin/cmd/noko/catalog_darwin.odin`

~~~~diff
@@ -79,2 +79,15 @@ catalog_dispatch :: proc(tail: []string) -> int {
|
+// One fixed line for a refused explicit root. It names no path.
+CATALOG_ROOT_REFUSED :: "noko: catalog unavailable: its folders must be private and reachable only through private folders\n"
+
+// A command that ends without an answer says why. The lines name no path.
+@(private = "file")
+CATALOG_NO_FOLDER :: "noko: catalog input folder unavailable\n"
+@(private = "file")
+CATALOG_INPUT_LIMIT :: "noko: catalog input too large\n"
+@(private = "file")
+CATALOG_ANSWER_LOST :: "noko: catalog answer could not be written\n"
+@(private = "file")
+CATALOG_NO_DEFINITION :: "noko: catalog definition was deleted\n"
+
|catalog_init :: proc(args: []string) -> int {
@@ -83,3 +96,6 @@ catalog_init :: proc(args: []string) -> int {
| access, found := catalog_cli_root(.Write)
- if found != .Ready { return 1 }
+ if found != .Ready {
+  if !access.fallback { _ = pdfcli.write_all(.Err, CATALOG_ROOT_REFUSED) }
+  return 1
+ }
| root := access.root
@@ -121,3 +137,3 @@ catalog_mutate :: proc(args: []string) -> int {
| if intent == .Import || intent == .Update {
-  cwd := catalog_input_directory(); if cwd < 0 { return 1 }
+  cwd := catalog_input_directory(); if cwd < 0 { _ = pdfcli.write_all(.Err, CATALOG_NO_FOLDER); return 1 }
|  defer _ = posix.close(posix.FD(cwd))
@@ -132,3 +148,3 @@ catalog_mutate :: proc(args: []string) -> int {
|   total += len(bytes)
-   if total > catalog.default_limits().max_total_bytes { return 1 }
+   if total > catalog.default_limits().max_total_bytes { _ = pdfcli.write_all(.Err, CATALOG_INPUT_LIMIT); return 1 }
|   items[i].bytes = bytes
@@ -147,3 +163,3 @@ catalog_mutate :: proc(args: []string) -> int {
| response, valid := receipt_json(output[:], receipt)
- if !valid || !pdfcli.write_all(.Out, response) { return 1 }
+ if !valid || !pdfcli.write_all(.Out, response) { _ = pdfcli.write_all(.Err, CATALOG_ANSWER_LOST); return 1 }
| return 0
@@ -170,3 +186,3 @@ catalog_receipt :: proc(args: []string) -> int {
| response, encoded := receipt_json(output[:], reply.receipt)
- if !encoded || !pdfcli.write_all(.Out, response) { return 1 }
+ if !encoded || !pdfcli.write_all(.Out, response) { _ = pdfcli.write_all(.Err, CATALOG_ANSWER_LOST); return 1 }
| return 0
@@ -327,3 +343,4 @@ catalog_source :: proc(args: []string) -> int {
| defer catalog.release_detail(&detail)
- if close_err != .None || detail.kind == .Delete { return 1 }
+ if close_err != .None { return catalog_exit(close_err) }
+ if detail.kind == .Delete { _ = pdfcli.write_all(.Err, CATALOG_NO_DEFINITION); return 1 }
| if !pdfcli.write_all(.Out, string(detail.bytes)) { return 1 }
@@ -361,3 +378,3 @@ catalog_pages :: proc(args: []string) -> int {
| response, encoded := pages_json(output[:], reply, q.kind)
- if !encoded || !pdfcli.write_all(.Out, response) { return 1 }
+ if !encoded || !pdfcli.write_all(.Out, response) { _ = pdfcli.write_all(.Err, CATALOG_ANSWER_LOST); return 1 }
| return 0
@@ -382,3 +399,3 @@ catalog_detail :: proc(args: []string) -> int {
| result, encoded := detail_json(buf[:], d)
- if !encoded || !pdfcli.write_all(.Out, result) { return 1 }
+ if !encoded || !pdfcli.write_all(.Out, result) { _ = pdfcli.write_all(.Err, CATALOG_ANSWER_LOST); return 1 }
| return 0
@@ -405,3 +422,3 @@ catalog_compare :: proc(args: []string) -> int {
| result, encoded := comparison_json(buf, c)
- if !encoded || !pdfcli.write_all(.Out, result) { return 1 }
+ if !encoded || !pdfcli.write_all(.Out, result) { _ = pdfcli.write_all(.Err, CATALOG_ANSWER_LOST); return 1 }
| return 0
~~~~

### `odin/cmd/noko/default_catalog_darwin.odin`

~~~~diff
@@ -88,4 +88,4 @@ default_area :: proc(home: string, area: approot.Area, create: bool, prefix: str
|
-// The explicit root exactly as before and without any output, else the default
-// folders. A read creates nothing.
+// The explicit root, else the default folders. A read creates nothing. A refused
+// explicit root prints nothing here, so every caller must say one line for it.
|catalog_cli_root :: proc(need: Catalog_Need, prefix := "noko: workflow: ") -> (Catalog_Access, Catalog_Found) {
@@ -158,4 +158,4 @@ catalog_cli_open :: proc(access: Catalog_Access, need: Catalog_Need, prefix := "
|// The catalog of one command, root and owner, or the exit status. unavailable
-// is the caller's present message for a refused explicit root.
-catalog_cli_acquire :: proc(need: Catalog_Need, unavailable := "") -> (access: Catalog_Access, owner: catalog.Owner, code: int) {
+// is the one line for a refused explicit root.
+catalog_cli_acquire :: proc(need: Catalog_Need, unavailable := CATALOG_ROOT_REFUSED) -> (access: Catalog_Access, owner: catalog.Owner, code: int) {
|	found: Catalog_Found
@@ -168,3 +168,3 @@ catalog_cli_acquire :: proc(need: Catalog_Need, unavailable := "") -> (access: C
|	case .Refused:
-		if !access.fallback && unavailable != "" {_ = pdfcli.write_all(.Err, unavailable)}
+		if !access.fallback {_ = pdfcli.write_all(.Err, unavailable)}
|		return access, {}, 1
~~~~

### `odin/cmd/noko/events_agent_child_darwin.odin`

~~~~diff
@@ -172,2 +172,3 @@ events_agent_child_main :: proc() -> int {
|	if found != .Ready {
+		if !access.fallback {_ = ees_write(.Err, "noko: events: catalog unavailable\n")}
|		return 1
~~~~

### `odin/cmd/noko/task_commands_darwin.odin`

~~~~diff
@@ -275,3 +275,3 @@ command_decide :: proc(database: string, command: ^tc.Command, arena: mem.Alloca
|	if input.decision_id == "" {return command_fail("invalid decision id")}
-	if failure := trl.decide_recovering(database, input, command_now(), arena); failure != "" {return command_fail(failure)}
+	if failure := trl.decide_task(database, input, command_now(), arena); failure != "" {return command_fail(failure)}
|	out := strings.builder_make(arena)
~~~~

### `odin/definitiongraphql/execute.odin`

~~~~diff
@@ -32,2 +32,23 @@ Request :: struct {
|	budget:      int, // escaped bytes that each selected document may occupy
+	refused:     bool, // an allocation of this request failed, so nothing built from it is complete
+}
+
+// An arena that remembers a refused allocation. Builders and appends drop the
+// error, so the result is checked once, before a publication and before the answer.
+// lifetime: it lives in the resolver's frame and no returned value keeps it.
+@(private)
+Watch :: struct {
+	backing: mem.Allocator,
+	refused: ^bool,
+}
+
+@(private)
+watch_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
+	w := cast(^Watch)data
+	out, err := w.backing.procedure(w.backing.data, mode, size, alignment, old, old_size, loc)
+	#partial switch mode {
+	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
+		if err != nil {w.refused^ = true}
+	}
+	return out, err
|}
@@ -72,2 +93,5 @@ resolve :: proc(host, who: rawptr, kind: gql.Op_Kind, field: string, args: gql.V
|	}
+	request.refused = false
+	watch := Watch{arena, &request.refused}
+	a := mem.Allocator{watch_allocate, &watch}
|	value: gql.Value
@@ -75,9 +99,10 @@ resolve :: proc(host, who: rawptr, kind: gql.Op_Kind, field: string, args: gql.V
|	switch op {
-	case .History: value, failure = history_query(request, args, arena)
-	case .Definition: value, failure = definition_query(request, args, arena)
-	case .Diff: value, failure = diff_query(request, args, arena)
-	case .Update, .Update_Prompt, .Restore, .Undo, .Redo: value, failure = navigate(request, op, args, arena)
-	case .Import: value, failure = import_definition(request, args, arena)
-	case .Export: value, failure = export_definition(request, args, arena)
+	case .History: value, failure = history_query(request, args, a)
+	case .Definition: value, failure = definition_query(request, args, a)
+	case .Diff: value, failure = diff_query(request, args, a)
+	case .Update, .Update_Prompt, .Restore, .Undo, .Redo: value, failure = navigate(request, op, args, a)
+	case .Import: value, failure = import_definition(request, args, a)
+	case .Export: value, failure = export_definition(request, args, a)
|	}
+	if failure == .None && request.refused {failure = .Definition_Unavailable}
|	if failure != .None {
@@ -143,3 +168,4 @@ valid_reason :: proc(reason: string) -> bool {
|object :: proc(a: mem.Allocator, fields: ..gql.Field_Value) -> gql.Value {
-	out := make([]gql.Field_Value, len(fields), a)
+	out, err := make([]gql.Field_Value, len(fields), a)
+	if err != nil {return {}}
|	copy(out, fields)
@@ -148,2 +174,10 @@ object :: proc(a: mem.Allocator, fields: ..gql.Field_Value) -> gql.Value {
|
+@(private)
+single :: proc(a: mem.Allocator, value: gql.Value) -> gql.Value {
+	out, err := make([]gql.Value, 1, a)
+	if err != nil {return {}}
+	out[0] = value
+	return gql.v_list(out)
+}
+
|@(private)
@@ -189,3 +223,4 @@ version_value :: proc(request: ^Request, info: Version_Info, a: mem.Allocator) -
|diff_value :: proc(rows: []Diff_Row, a: mem.Allocator) -> gql.Value {
-	items := make([]gql.Value, len(rows), a)
+	items, err := make([]gql.Value, len(rows), a)
+	if err != nil {return {}}
|	for row, i in rows {
@@ -228,3 +263,4 @@ history_query :: proc(request: ^Request, args: gql.Value, a: mem.Allocator) -> (
|	name, _ := text_arg(args, "workflowName")
-	items := make([]gql.Value, len(rows), a)
+	items, err := make([]gql.Value, len(rows), a)
+	if err != nil {return {}, .Definition_Unavailable}
|	for row, i in rows {
@@ -324,6 +360,7 @@ admit :: proc(gate: rawptr, document: []u8) -> Domain_Error {
|		_ = projected(g.request, document, g.arena) or_return
-		return .None
+		return .Definition_Unavailable if g.request.refused else .None
|	}
|	tree := projected(g.request, document, g.arena) or_return
-	if !fits(g.request, json_write(tree, g.arena)) {return .Definition_Unavailable}
+	text := json_write(tree, g.arena)
+	if g.request.refused || !fits(g.request, text) {return .Definition_Unavailable}
|	return .None
@@ -333,2 +370,4 @@ admit :: proc(gate: rawptr, document: []u8) -> Domain_Error {
|publish :: proc(request: ^Request, publication: Publication, a: mem.Allocator) -> (Version_Info, Domain_Error) {
+	// A shortened document must never reach the store.
+	if request.refused {return {}, .Definition_Unavailable}
|	api := request.api
@@ -491,2 +530,3 @@ export_definition :: proc(request: ^Request, args: gql.Value, a: mem.Allocator)
|	write := flag_arg(input, "writeToSource")
+	if request.refused {return {}, .Definition_Unavailable}
|	if write {
@@ -497,5 +537,4 @@ export_definition :: proc(request: ^Request, args: gql.Value, a: mem.Allocator)
|	}
-	files := make([]gql.Value, 1, a)
-	files[0] = object(a, {"path", gql.v_str("workflow.json")}, {"content", gql.v_str(content)})
-	return object(a, {"files", gql.v_list(files)}, {"wroteToSource", gql.v_bool(write)}), .None
+	files := single(a, object(a, {"path", gql.v_str("workflow.json")}, {"content", gql.v_str(content)}))
+	return object(a, {"files", files}, {"wroteToSource", gql.v_bool(write)}), .None
|}
@@ -538,3 +577,12 @@ probe_resolve :: proc(host, who: rawptr, kind: gql.Op_Kind, field: string, args:
|	probe.called = true
-	mark := gql.v_str(probe.mark)
+	refused := false
+	watch := Watch{a, &refused}
+	value := probe_value(probe.mark, op, mem.Allocator{watch_allocate, &watch})
+	if refused {return {}, .Failed}
+	return value, .None
+}
+
+@(private)
+probe_value :: proc(text: string, op: Operation, a: mem.Allocator) -> gql.Value {
+	mark := gql.v_str(text)
|	one := gql.v_str("1")
@@ -542,8 +590,6 @@ probe_resolve :: proc(host, who: rawptr, kind: gql.Op_Kind, field: string, args:
|	row := object(a, {"path", gql.v_str("/a")}, {"op", gql.v_str("replace")}, {"before", mark}, {"after", mark})
-	rows := make([]gql.Value, 1, a)
-	rows[0] = row
+	rows := single(a, row)
|	switch op {
|	case .History:
-		audit := make([]gql.Value, 1, a)
-		audit[0] = object(a,
+		return single(a, object(a,
|			{"auditId", one},
@@ -556,14 +602,12 @@ probe_resolve :: proc(host, who: rawptr, kind: gql.Op_Kind, field: string, args:
|			{"retained", gql.v_bool(true)},
-		)
-		return gql.v_list(audit), .None
-	case .Definition: return version, .None
-	case .Diff: return gql.v_list(rows), .None
-	case .Update, .Update_Prompt, .Restore, .Undo, .Redo: return object(a, {"version", version}), .None
-	case .Import: return object(a, {"outcome", gql.v_str("differs")}, {"version", version}, {"diff", gql.v_list(rows)}), .None
+		))
+	case .Definition: return version
+	case .Diff: return rows
+	case .Update, .Update_Prompt, .Restore, .Undo, .Redo: return object(a, {"version", version})
+	case .Import: return object(a, {"outcome", gql.v_str("differs")}, {"version", version}, {"diff", rows})
|	case .Export:
-		files := make([]gql.Value, 1, a)
-		files[0] = object(a, {"path", gql.v_str("workflow.json")}, {"content", mark})
-		return object(a, {"files", gql.v_list(files)}, {"wroteToSource", gql.v_bool(false)}), .None
+		files := single(a, object(a, {"path", gql.v_str("workflow.json")}, {"content", mark}))
+		return object(a, {"files", files}, {"wroteToSource", gql.v_bool(false)})
|	}
-	return {}, .Failed
+	return {}
|}
~~~~

### `odin/definitiongraphql/json.odin`

~~~~diff
@@ -418,3 +418,4 @@ parse_patch :: proc(text: string, a: mem.Allocator) -> (operations: []Patch_Oper
|	if !parsed || root.kind != .Array || len(root.items) > MAX_PATCH_OPERATIONS {return nil, false}
-	out := make([]Patch_Operation, len(root.items), a)
+	out, err := make([]Patch_Operation, len(root.items), a)
+	if err != nil {return nil, false}
|	names := [Patch_Kind]string{.Add = "add", .Remove = "remove", .Replace = "replace", .Test = "test"}
~~~~

### `odin/definitiongraphql/memoryhost/contract_test.odin`

~~~~diff
@@ -426,3 +426,9 @@ contract_variables_operation_name_and_retention :: proc(t: ^testing.T) {
|	defer stop(b)
-	body, outcome := send(t, b, `{"query":"query A($n: String!) { picked: workflowDefinition(workflowName: $n) { revision } } query B { workflowDefinition(workflowName: \"other\") { revision } }","operationName":"A","variables":{"n":"safe"}}`)
+	// Root fields are charged over every operation of the document.
+	two, two_outcome := send(t, b, `{"query":"query A($n: String!) { picked: workflowDefinition(workflowName: $n) { revision } } query B { workflowDefinition(workflowName: \"other\") { revision } }","operationName":"A","variables":{"n":"safe"}}`)
+	testing.expect_value(t, two_outcome, gql.Outcome.Rejected)
+	testing.expect_value(t, two, `{"errors":[{"message":"Resource limit exceeded","extensions":{"code":"RESOURCE_LIMIT","limit":"root_fields"}}]}`)
+	_, wrong := send(t, b, `{"query":"query A($n: String!) { picked: workflowDefinition(workflowName: $n) { revision } }","operationName":"B","variables":{"n":"safe"}}`)
+	testing.expect_value(t, wrong, gql.Outcome.Rejected)
+	body, outcome := send(t, b, `{"query":"query A($n: String!) { picked: workflowDefinition(workflowName: $n) { revision } }","operationName":"A","variables":{"n":"safe"}}`)
|	testing.expect_value(t, outcome, gql.Outcome.Data)
@@ -440 +446,62 @@ contract_variables_operation_name_and_retention :: proc(t: ^testing.T) {
|}
+
+// Refuses exactly one request and grants every later one.
+// lifetime: the test owns it and backing for the whole call.
+@(private = "file")
+Refuse_One :: struct {
+	backing: mem.Allocator,
+	at:      int,
+	hit:     bool,
+}
+
+@(private = "file")
+refuse_one :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
+	f := (^Refuse_One)(data)
+	#partial switch mode {
+	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
+		f.at -= 1
+		if f.at == 0 {
+			f.hit = true
+			return nil, .Out_Of_Memory
+		}
+	}
+	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
+}
+
+@(test)
+contract_one_refused_allocation_never_shortens_a_document :: proc(t: ^testing.T) {
+	input := []gql.Field_Value {
+		{"workflowName", gql.v_str("safe")},
+		{"expectedVersionId", gql.v_str("1")},
+		{"expectedRevision", gql.v_int(1)},
+		{"patchJson", gql.v_str(`[{"op":"replace","path":"/name","value":"two"}]`)},
+	}
+	args := gql.v_obj([]gql.Field_Value{{"input", gql.v_obj(input)}})
+	answered := false
+	for at := 1; at < 4000 && !answered; at += 1 {
+		b := start(t)
+		// The arena itself always grants. Only the request sees the refusal.
+		arena: virtual.Arena
+		testing.expect(t, virtual.arena_init_growing(&arena) == nil)
+		one := Refuse_One{virtual.arena_allocator(&arena), at, false}
+		request := dg.Request{api = &b.api, budget = max(int)}
+		value, err := dg.resolve(&request, dg.principal(&b.api), .Mutation, "updateWorkflowDefinition", args, mem.Allocator{refuse_one, &one})
+		flow := find(&b.host, SAFE)
+		if b.host.publications != 0 {
+			testing.expectf(t, flow.docs[2] == `{"name":"two","prompt":"first","secret":"private-sentinel"}`, "allocation %d published %s", at, flow.docs[2])
+		}
+		if one.hit {
+			testing.expectf(t, err == .Failed, "allocation %d was refused and still answered", at)
+		} else {
+			answered = true
+			version, _ := gql.value_get(value, "version")
+			id, _ := gql.value_get(version, "versionId")
+			text, _ := gql.value_get(version, "documentJson")
+			testing.expect(t, err == .None && id.s == "2" && text.s == `{"name":"two","prompt":"first"}`)
+			testing.expect(t, at > 20)
+		}
+		virtual.arena_destroy(&arena)
+		stop(b)
+	}
+	testing.expect(t, answered)
+}
~~~~

### `odin/memory/store/retention_test.odin`

~~~~diff
@@ -582,2 +582,30 @@ unsafe_sidecars_and_links_are_refused :: proc(t: ^testing.T) {
|
+// A writer that stopped before its first sync leaves a journal of zero bytes.
+// Strict readers refuse it. A plain read removes it and shows the committed state.
+@(test)
+plain_read_settles_a_cold_journal :: proc(t: ^testing.T) {
+	root := r_root(t)
+	defer r_drop(root)
+	testing.expect_value(t, r_put(root, "a", "k", .Put, 0, "d1", "v"), Error.None)
+	_, _, _, serr := snapshot(root, "a", "s")
+	testing.expect_value(t, serr, Error.None)
+	journal := strings.clone_to_cstring(fmt.tprintf("%s/memory.sqlite-journal", root), context.temp_allocator)
+	fd := posix.open(journal, {.CREAT, .EXCL, .WRONLY}, {.IRUSR, .IWUSR})
+	testing.expect(t, fd >= 0)
+	zero: [512]u8
+	testing.expect(t, posix.write(fd, raw_data(zero[:]), len(zero)) == len(zero))
+	testing.expect(t, posix.close(fd) == .OK)
+	_, busy := gc_dry_run(root, {}, false, 10)
+	testing.expect_value(t, busy, Error.Busy)
+	testing.expect(t, posix.access(journal) == .OK)
+	v, err := get(root, "a", "k", 0)
+	testing.expect_value(t, err, Error.None)
+	testing.expect_value(t, string(v), "v")
+	destroy_bytes(v)
+	testing.expect(t, posix.access(journal) != .OK)
+	plan, perr := r_plan(root)
+	testing.expect_value(t, perr, Error.None)
+	destroy_plan(plan)
+}
+
|when FAULTS {
@@ -590,2 +618,5 @@ when FAULTS {
|		busy_b: Error,
+		get:    Error,
+		seen:   bool,
+		kept:   bool, // the journal of the live writer outlived a refused read
|		token:  memory.Digest,
@@ -605,2 +636,9 @@ when FAULTS {
|		hook_state.stage = int(e3)
+		// A plain read beside the live writer serves the committed state.
+		v, e4 := get(hook_state.root, "a", "k", 0)
+		hook_state.seen = string(v) == "v"
+		destroy_bytes(v)
+		hook_state.get = e4
+		journal := strings.clone_to_cstring(fmt.tprintf("%s/memory.sqlite-journal", hook_state.root), context.temp_allocator)
+		hook_state.kept = posix.access(journal) == .OK
|		hook = saved
@@ -629,2 +667,4 @@ when FAULTS {
|		testing.expect_value(t, Error(hook_state.stage), Error.Busy)
+		testing.expect_value(t, hook_state.get, Error.None)
+		testing.expect(t, hook_state.seen && hook_state.kept)
|		// The bytes are active, so they are protected after the commit.
@@ -660,2 +700,4 @@ when FAULTS {
|		testing.expect_value(t, Error(hook_state.stage), Error.Busy)
+		testing.expect_value(t, hook_state.get, Error.None)
+		testing.expect(t, hook_state.seen && hook_state.kept)
|		destroy_plan(applied)
~~~~

### `odin/memory/store/store_darwin.odin`

~~~~diff
@@ -259,2 +259,7 @@ open_conn :: proc(root: string, mode: Mode, strict := false) -> (c: Conn, err: E
|	}
+	if mode == .Read {
+		if e := settle_journal(&c); e != .None {
+			return c, e
+		}
+	}
|	begin: cstring = "BEGIN IMMEDIATE"
@@ -272,2 +277,25 @@ open_conn :: proc(root: string, mode: Mode, strict := false) -> (c: Conn, err: E
|
+// A writer that stopped before its first sync leaves a journal without a valid
+// header. SQLite does not call it hot, so no read removes it, and every strict
+// read-only open would stay busy. Leaving the persistent mode makes SQLite
+// recover a hot journal, then delete the file under its write lock. While a
+// live writer holds that lock the journal stays.
+@(private)
+settle_journal :: proc(c: ^Conn) -> Error {
+	st: posix.stat_t
+	if posix.fstatat(c.dir, DB_NAME + "-journal", &st, {.SYMLINK_NOFOLLOW}) != .OK {
+		return .None if posix.errno() == .ENOENT else .Io
+	}
+	// Anything else than our own journal is left to SQLite as before.
+	if sys_mode(st) != 0o100600 || u32(st.st_uid) != u32(posix.geteuid()) || st.st_nlink != 1 {
+		return .None
+	}
+	for sql in ([2]cstring{"PRAGMA journal_mode=PERSIST", "PRAGMA journal_mode=DELETE"}) {
+		if e := exec(c.db, sql); e != .None {
+			return e
+		}
+	}
+	return .None
+}
+
|// Create the database file for an initializing put. An existing file,
~~~~

### `odin/pkgstore/local/faults_darwin_test.odin`

~~~~diff
@@ -97,2 +97,4 @@ fixture :: proc(t: ^testing.T) -> (f: ^Fixture) {
|fixture_destroy :: proc(f: ^Fixture) {
+	context.allocator = vmem.arena_allocator(&f.arena)
+	context.temp_allocator = context.allocator
|	work_destroy(&f.setup)
~~~~

### `odin/records/pattern.odin`

~~~~diff
@@ -206,2 +206,28 @@ enqueue :: proc(m: ^Machine, l, j: int) {
|
+// Bytes from pos that match_branch would pass without a live state, charged and
+// polled exactly as match_branch does: one step for a boundary where a front
+// anchor cannot hold, two where the first atom starts and fails. Only ASCII is
+// passed, so a skipped byte is a whole scalar. A line feed is never passed.
+@(private)
+skip_dead :: proc(alt: Alt, first: Slot, text: string, pos: int, after_lf: bool, r: ^Query_Result, run: Run) -> (n: int, stop: Reason) {
+	units := 2
+	if alt.front {
+		if pos == 0 || after_lf {return 0, .None}
+		units = 1
+	} else if first.mode != .Plain && first.mode != .Plus {
+		return 0, .None
+	}
+	for i in pos ..< len(text) {
+		c := text[i]
+		if c >= utf8.RUNE_SELF || c == '\n' || (units == 2 && rune(c) == first.r) {break}
+		for _ in 0 ..< units {
+			if run.poll != nil && run.poll(run.data, r.visited) {return n, .Interrupted}
+			if r.steps >= run.limit {return n, .Transitions}
+			r.steps += 1
+		}
+		n += 1
+	}
+	return n, .None
+}
+
|// Match one branch against the text. Every scalar boundary including the
@@ -221,3 +247,10 @@ match_branch :: proc(m: ^Machine, b: int, text: string, r: ^Query_Result, run: R
|	after_lf := false
+	first := m.slots[base]
|	for {
+		if m.lens[cur] == 0 {
+			// Boundaries where no state lives and none can start.
+			skipped, s := skip_dead(alt, first, text, pos, after_lf, r, run)
+			if s != .None {return false, s}
+			if skipped > 0 {pos, after_lf = pos + skipped, false}
+		}
|		if s := charge(r, run); s != .None {
~~~~

### `odin/statestep/host/host_darwin_test.odin`

~~~~diff
@@ -150,3 +150,3 @@ a_new_directory_answers_reads_without_a_hit :: proc(t: ^testing.T) {
|	testing.expect(t, strings.contains(listed.text, `"count":0`))
-	testing.expect_value(t, step(dir, .Routine_Get, `{"routineId":"r"}`).text, refused("noko/routine-get", "missing"))
+	testing.expect_value(t, step(dir, .Routine_Get, `{"routineId":"00000000000000000000000000000001"}`).text, refused("noko/routine-get", "missing"))
|	testing.expect(t, !os.exists(strings.concatenate({dir, "/routines/routines.db"}, context.temp_allocator)))
~~~~

### `odin/storagecompact/check.py`

~~~~diff
@@ -19,2 +19,4 @@ sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
|import check_modes  # noqa: E402
+sys.path.insert(0, str(ROOT / "tests"))
+from private_scratch import private_scratch  # noqa: E402
|
@@ -23,2 +25,4 @@ RUN = run_dir(ROOT) / "storagecompact-check"
|RUN.mkdir()
+# The product refuses a store below a folder that others can write.
+PRIVATE = private_scratch(RUN)
|DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
@@ -69,3 +73,3 @@ run("lean", [".raven/raven", "lean", "prove", "odin/storagecompact/proofs/Storag
|for mode in check_modes.select(("none", "speed")):
-    fixture = RUN / f"fixture-{mode}"
+    fixture = PRIVATE / f"fixture-{mode}"
|    (fixture / ".raven").mkdir(parents=True, mode=0o700)
@@ -125,3 +129,3 @@ for label, extra in check_modes.select((("checked", ["-debug"]), ("speed", ["-o:
|run("linkage", ["nm", RUN / f"noko-{check_modes.last('checked')}"], contains=["sqlite3_db_readonly", "sqlite3_file_control"])
-run("cli", ["python", "-B", "tests/storage_compact/check.py", RUN / "cli", binaries["checked"],
+run("cli", ["python", "-B", "tests/storage_compact/check.py", PRIVATE / "cli", binaries["checked"],
|            check_modes.path(binaries, "speed"), binaries["pause"]])
~~~~

### `odin/taskreconcile/local/decide_darwin.odin`

~~~~diff
@@ -18,27 +18,2 @@ Decide_Input :: struct {
|
-@(private = "file")
-Attempt_Row :: struct {
-	id, session, state, payload:     string,
-	generation, superseded_by_fence: i64,
-}
-
-@(private = "file")
-latest_attempt :: proc(db: ^Db, task: string) -> (row: Attempt_Row, found, ok: bool) {
-	stmt := prepare(db, "SELECT attempt_id,session_id,state,payload_json,generation,COALESCE(superseded_by_fence,-1) FROM work_attempts WHERE task_id=?1 ORDER BY generation DESC LIMIT 1", {task}) or_return
-	defer _ = sqlite3_finalize(stmt)
-	rc := sqlite3_step(stmt)
-	if rc == STEP_DONE {return {}, false, true}
-	if rc != STEP_ROW {
-		db_note(db)
-		return
-	}
-	row.id = column_string(db, stmt, 0) or_return
-	row.session = column_string(db, stmt, 1) or_return
-	row.state = column_string(db, stmt, 2) or_return
-	row.payload = column_string(db, stmt, 3) or_return
-	row.generation = column_integer(stmt, 4) or_return
-	row.superseded_by_fence = column_integer(stmt, 5) or_return
-	return row, true, true
-}
-
|// The verified stored session. A missing or unverifiable one is not loaded.
@@ -153,2 +128,22 @@ decide_task :: proc(database: string, input: Decide_Input, now: tr.Instant, allo
|	if !cancel_ok {return db_message(db)}
+	// A reject or rerun of a task left running by a fenced owner reconciles that
+	// attempt and records the decision in one transaction. A refused decision
+	// rolls the reconciliation back.
+	if input.choice == .Reject || input.choice == .Rerun {
+		newer, newer_ok := one_integer(db, "SELECT count(*) FROM work_attempts WHERE task_id=?1 AND generation>=?2 AND attempt_id<>?3", {input.task, attempt.generation, attempt.id})
+		leased, leased_ok := one_integer(db, "SELECT count(*) FROM work_leases l JOIN work_attempts a ON a.session_id=l.session_id WHERE a.task_id=?1 AND l.state='active'", {input.task})
+		if !newer_ok || !leased_ok {return db_message(db)}
+		if tc.recoverable({
+			running = row.state == "running",
+			terminal = newer == 0 && attempt.state == "terminal",
+			fenced = attempt.launch_phase == "fenced",
+			superseded_by_fence = attempt.superseded_by_fence,
+			task_fence = row.fence,
+			leased = leased != 0,
+			cancel_pending = cancelling != 0,
+		}) {
+			if !reconcile_fenced(db, input.task, attempt.session, "needsDecision") {return db_message(db)}
+			row.state, attempt.state = "needsDecision", "reconciled"
+		}
+	}
|	facts := tc.Facts{
~~~~

### `odin/taskreconcile/local/local_darwin_test.odin`

~~~~diff
@@ -18,3 +18,3 @@ ROWS := [?]cstring {
|	"PRAGMA user_version=15",
-	`INSERT INTO workflow_runtime_snapshots VALUES('s','s',NULL,'{"sessionId":"s","rootSessionId":"s","status":"running","failureKind":null,"updatedAt":"2020-01-01T00:00:00Z","_rielaExecutionCount":0,"_rielaExecutionWitness":"4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945"}')`,
+	`INSERT INTO workflow_runtime_snapshots VALUES('s','s',NULL,'{"sessionId":"s","rootSessionId":"s","status":"running","failureKind":null,"updatedAt":"1970-01-01T00:02:00Z","_rielaExecutionCount":0,"_rielaExecutionWitness":"4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945"}')`,
|	`INSERT INTO work_tasks VALUES('t','i',1,3,'running','{"id":"t","version":1,"fence":3,"state":"running"}')`,
~~~~

### `odin/taskreconcile/local/tasks_darwin.odin`

~~~~diff
@@ -9,5 +9,3 @@ package reconcilestore
|import "core:sys/posix"
-import tr ".."
|import st "../../runstore"
-import tc "../../taskcommand"
|
@@ -166,78 +164 @@ accept_clear :: proc(db: ^Db, task: string, row: ^Task_Row, attempt: ^Attempt_Ro
|}
-
-// `decide` for the CLI. A reject or rerun of a task left running by a fenced
-// owner reconciles that attempt and records the decision in one transaction.
-// Every other case is decide_task.
-decide_recovering :: proc(database: string, input: Decide_Input, now: tr.Instant, allocator := context.allocator) -> (message: string) {
-	if input.choice == .Reject || input.choice == .Rerun {
-		orphaned, outcome := decide_orphan(database, input, now, allocator)
-		if orphaned {return outcome}
-	}
-	return decide_task(database, input, now, allocator)
-}
-
-// handled is false, with nothing written, when there is no fenced owner to
-// recover. A refused decision rolls the reconciliation back.
-@(private = "file")
-decide_orphan :: proc(database: string, input: Decide_Input, now: tr.Instant, allocator := context.allocator) -> (handled: bool, message: string) {
-	w := Writer{db = {allocator = allocator}}
-	defer writer_end(&w)
-	if wrong := writer_begin(&w, database); wrong != "" {return true, wrong}
-	db := &w.db
-
-	attempt, attempted, attempt_read := latest_attempt(db, input.task)
-	if !attempt_read {return true, db_message(db)}
-	row, found, read := task_row(db, input.task)
-	if !read {return true, db_message(db)}
-	if !attempted || !found || !row.consistent {return}
-
-	cancelling, a := one_integer(db, "SELECT count(*) FROM work_cancellations WHERE session_id=?1 AND (pending<>0 OR pending_handover<>0)", {attempt.session})
-	newer, b := one_integer(db, "SELECT count(*) FROM work_attempts WHERE task_id=?1 AND generation>=?2 AND attempt_id<>?3", {input.task, attempt.generation, attempt.id})
-	leased, c := one_integer(db, "SELECT count(*) FROM work_leases l JOIN work_attempts a ON a.session_id=l.session_id WHERE a.task_id=?1 AND l.state='active'", {input.task})
-	if !a || !b || !c {return true, db_message(db)}
-	if !tc.recoverable({
-		running = row.state == "running",
-		terminal = newer == 0 && attempt.state == "terminal",
-		fenced = attempt.launch_phase == "fenced",
-		superseded_by_fence = attempt.superseded_by_fence,
-		task_fence = row.fence,
-		leased = leased != 0,
-		cancel_pending = cancelling != 0,
-	}) {
-		return
-	}
-	if !reconcile_fenced(db, input.task, attempt.session, "needsDecision") {return true, db_message(db)}
-
-	active, d := one_integer(db, "SELECT count(*) FROM work_attempts WHERE task_id=?1 AND state IN ('prepared','running')", {input.task})
-	reserved, e := one_integer(db, "SELECT count(*) FROM work_pending_reservations WHERE task_id=?1 AND consumed=0", {input.task})
-	if !d || !e {return true, db_message(db)}
-	// Recovery established the latest, unleased and uncancelled attempt.
-	verdict := tc.decide(input.choice, {
-		needs_decision = true,
-		version = row.version,
-		expected = input.expected,
-		fence = row.fence,
-		superseded_by_fence = attempt.superseded_by_fence,
-		reconciled = true,
-		latest = true,
-		busy = active != 0,
-		reserved = reserved != 0,
-	})
-	if verdict.refusal != .None {return true, tc.refusal_message(verdict.refusal)}
-
-	used, f := one_integer(db, "SELECT count(*) FROM work_decisions WHERE id=?1", {input.decision_id})
-	if !f {return true, db_message(db)}
-	if used != 0 {return true, "decision id conflict"}
-	kind := `{"kind":"reject","reason":""}` if input.choice == .Reject else `{"kind":"rerun","from_step_id":null}`
-	stamp_buf: [tr.TIMESTAMP_BYTES]u8
-	stamp := tr.format_rfc3339(now, .Millis, &stamp_buf)
-	state := tc.effect_state(verdict.effect)
-	written := run(db, "INSERT INTO work_decisions(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,json_object('id',?1,'task_id',?2,'attempt_id',?4,'producer','human','kind',json(?5),'reason',?6,'caused_by',json('[]'),'created_at',?7))",
-			{input.decision_id, input.task, attempt.session, attempt.id, kind, input.principal, stamp}, 1) &&
-		run(db, "INSERT INTO work_decision_applications(decision_id,payload_json) VALUES(?1,json_object('attemptId',?2,'fromVersion',?3,'taskId',?4,'toVersion',?5))",
-			{input.decision_id, attempt.id, row.version, input.task, verdict.version}, 1) &&
-		run(db, "UPDATE work_tasks SET state=?3,version=?4,payload_json=json_set(payload_json,'$.state',?3,'$.version',?4) WHERE id=?1 AND version=?2 AND fence=?5",
-			{input.task, row.version, state, verdict.version, verdict.fence}, 1)
-	if !written {return true, db_message(db)}
-	return true, writer_commit(&w)
-}
~~~~

### `odin/webauth/local/service_darwin.odin`

~~~~diff
@@ -297,3 +297,3 @@ login_finish :: proc(
|	subject, find_err := authlocal.find_active_credential(&service.users, input.id, allocator)
-	if find_err != .None {return {}, from_store(find_err)}
+	if find_err != .None {return {}, .Unauthorized if find_err == .Missing else from_store(find_err)}
|	defer authlocal.release_subject(&subject, allocator)
~~~~

### `odin/workboard/treereplay/main.odin`

~~~~diff
@@ -12,2 +12,3 @@ import "core:crypto/ed25519"
|import "core:fmt"
+import vmem "core:mem/virtual"
|import "core:mem"
@@ -44,2 +45,3 @@ Actor :: struct {
|Replay_State :: struct {
+	models: vmem.Arena, // owns the link lists of cur and prev, released by cleanup
|	board:                   wb.State,
@@ -171,2 +173,3 @@ cleanup :: proc(s: ^Replay_State) {
|	if s.started {wb.state_release(&s.board)}
+	vmem.arena_destroy(&s.models)
|	s^ = {}
@@ -344,2 +347,5 @@ observe :: proc(s: ^Replay_State) {
|			case .Returned: m.ph[slot - 1] = 4
+			case .Suspended: m.ph[slot - 1] = 5
+			case .Interrupted: m.ph[slot - 1] = 6
+			case .Cancelled: m.ph[slot - 1] = 7
|			}
@@ -351,2 +357,4 @@ observe :: proc(s: ^Replay_State) {
|	}
+	m.lk = make([dynamic]u64, vmem.arena_allocator(&s.models))
+	m.lid = make([dynamic]u64, vmem.arena_allocator(&s.models))
|	for l in s.board.links {
@@ -398,3 +406,6 @@ main :: proc() {
|	if code := q.run_cli(driver); code != 0 {os.exit(code)}
-	if runs == 0 || steps == 0 {os.exit(1)}
+	// A minimized trace may hold only the initial state. The gate requires steps
+	// of every full replay.
+	if runs == 0 {os.exit(1)}
+	fmt.println("replayed steps:", steps)
|}
~~~~

### `odin/workdeliverables/deliverables_test.odin`

~~~~diff
@@ -9,3 +9,3 @@ import "core:testing"
|REPO_OK :: `{"kind":"repository","repository":{"root":"/r","remote":"origin","branch":"main","baseRevision":"abc","dirtyPaths":[],"state":{"kind":"published"},"headCommit":"def"}}`
-DOC_OK :: `{"kind":"document","document":{"store":"docs","ids":[],"producedByStepIds":["s1"],"instance":""}}`
+DOC_OK :: `{"kind":"document","document":{"store":"docs","ids":[],"producedByStepIds":["s1"],"instance":"i"}}`
|LOCAL_OK :: `{"kind":"localOnly","localOnly":{"kind":"scratch","path":"/tmp/x"}}`
@@ -27,5 +27,5 @@ bundle :: proc(files: int, each_bytes: u64, written := "2024-02-29T10:20:30.5+05
|		if i > 0 {strings.write_byte(&b, ',')}
-		fmt.sbprintf(&b, `{"path":"f%d","sha256":"%s","bytes":%d}`, i, sha, each_bytes)
+		fmt.sbprintf(&b, `{{"path":"f%d","sha256":"%s","bytes":%d}}`, i, sha, each_bytes)
|	}
-	fmt.sbprintf(&b, `],"location":{"kind":"gitRef","locator":"refs/x","digest":"d","writtenAt":"%s"}}}`, written)
+	fmt.sbprintf(&b, `],"location":{{"kind":"gitRef","locator":"refs/x","digest":"d","writtenAt":"%s"}}}}}}`, written)
|	return strings.clone(strings.to_string(b), context.temp_allocator)
@@ -38,2 +38,3 @@ accepts_each_kind_and_keeps_empty_arrays :: proc(t: ^testing.T) {
|	expect_meta(t, LOCAL_OK, .None)
+	expect_meta(t, `{"kind":"document","document":{"store":"docs","ids":[],"producedByStepIds":["s1"],"instance":""}}`, .Invalid)
|	expect_meta(t, `{"kind":"localOnly","localOnly":{"kind":"k","path":"p","bytes":18446744073709551615}}`, .None)
@@ -101,3 +102,3 @@ bundle_limits_dates_and_hashes :: proc(t: ^testing.T) {
|nesting_and_entry_bounds :: proc(t: ^testing.T) {
-	deep := strings.concatenate({`{"kind":"document","document":{"store":"s","ids":`, strings.repeat("[", 20), strings.repeat("]", 20), `,"producedByStepIds":[]}}`}, context.temp_allocator)
+	deep := strings.concatenate({`{"kind":"document","document":{"store":"s","ids":`, strings.repeat("[", 20, context.temp_allocator), strings.repeat("]", 20, context.temp_allocator), `,"producedByStepIds":[]}}`}, context.temp_allocator)
|	expect_meta(t, deep, .Limit)
~~~~

### `odin/workdeliverables/store/conn_darwin.odin`

~~~~diff
@@ -192,2 +192,9 @@ open_conn :: proc(root_fd: i32, id: Binding_Id, mode: Mode) -> (c: Conn, found:
|	c.in_txn = true
+	if mode == .Read {
+		// The first record was rolled back, so no transaction ever committed here.
+		// That is missing storage. A file with a page but no format stays corrupt.
+		pages, e := scalar(c.db, "PRAGMA page_count")
+		if e != .None {return c, false, e}
+		if pages == 0 {return c, false, .None}
+	}
|	if why = validate(&c, id, mode == .Write); why != .None {return c, false, why}
~~~~

### `odin/workdeliverables/store/store_darwin.odin`

~~~~diff
@@ -593,2 +593,4 @@ verify :: proc(h: ^Handle, req: Verify_Request) -> (r: Verify_Result) {
|	}
+	// A row of a retired parent is owned here too. Releasing no row is a no-op.
+	defer row_release(&row, h.allocator)
|	if !rfound || row.fence != req.fence {
@@ -597,3 +599,2 @@ verify :: proc(h: ^Handle, req: Verify_Request) -> (r: Verify_Result) {
|	}
-	defer row_release(&row, h.allocator)
|	if !row_valid(&row, h.allocator) {
~~~~

### `tests/adapters_test.py`

~~~~diff
@@ -2250,3 +2250,3 @@ class Transports(Adapter):
|                    failures.clear()
-                    fixtures = types.SimpleNamespace(ENV={"PATH": "/usr/bin:/bin"}, WORK=self.folder,
+                    fixtures = types.SimpleNamespace(ENV={"PATH": "/usr/bin:/bin"}, WORK=self.folder, drain=lambda: 0,
|                                                     cleanup=release)
~~~~

### `tests/boardlinks/check.py`

~~~~diff
@@ -49,2 +49,9 @@ CONTROLS = {
|
+def require_steps(text):
+    """A full replay that applied no action proves nothing. A minimized trace may."""
+    found = re.findall(r"^replayed steps: (\d+)$", text, flags=re.M)
+    if len(found) != 1 or int(found[0]) == 0:
+        raise RuntimeError("the full replay applied no step:\n" + text[-1000:])
+
+
|def require(ok, detail):
@@ -191,3 +198,3 @@ def model(g):
|    g.run("replay-build-clean", ["odin", "build", TESTS / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
-    g.run("replay-clean", [clean, *traces], env=scratch)
+    require_steps(g.run("replay-clean", [clean, *traces], env=scratch))
|    for mutant, (_, _, field) in CONTROLS.items():
@@ -213,3 +220,3 @@ def model(g):
|                                                       "minimized": str(minimized.relative_to(ROOT))}
-    g.run("replay-clean-final", [clean, *traces], env=scratch)
+    require_steps(g.run("replay-clean-final", [clean, *traces], env=scratch))
|
~~~~

### `tests/boardlinks/replay/main.odin`

~~~~diff
@@ -333,3 +333,6 @@ main :: proc() {
|	if code := q.run_cli(driver); code != 0 {os.exit(code)}
-	if runs == 0 || steps == 0 {os.exit(1)}
+	// A minimized trace may hold only the initial state. The gate requires steps
+	// of every full replay.
+	if runs == 0 {os.exit(1)}
+	fmt.println("replayed steps:", steps)
|}
~~~~

### `tests/definition_edits/check.py`

~~~~diff
@@ -715,4 +715,4 @@ INPUTS = {"updateWorkflowDefinitionPrompt": "UpdateWorkflowDefinitionPromptInput
|
-def mutate(server, field, version, revision, n, select_text=SELECT, **extra):
-    query = "mutation($input: %s!) { %s(input: $input) %s }" % (INPUTS[field], field, select_text)
+def mutate(server, operation, version, revision, n, select_text=SELECT, **extra):
+    query = "mutation($input: %s!) { %s(input: $input) %s }" % (INPUTS[operation], operation, select_text)
|    value = {"workflowName": "demo", "expectedVersionId": str(version), "expectedRevision": revision,
~~~~

### `tests/definition_history/check.py`

~~~~diff
@@ -44,3 +44,9 @@ CATALOG_TESTS = ("definition_history_orders_movement_and_resets", "definition_hi
|                 "definition_publication_records_audited_branch_starts",
-                 "definition_history_audit_upgrade_keeps_rows_and_fails_closed")
+                 "definition_history_audit_upgrade_keeps_rows_and_fails_closed",
+                 "definition_history_reader_rollback_failure_returns_empty",
+                 "definition_history_reader_busy_close_retains_fences",
+                 "definition_publication_replay_rollback_failure_returns_empty",
+                 "definition_history_reader_teardown_matrix",
+                 "definition_history_reader_failures_end_cleanly",
+                 "definition_writes_failing_late_return_nothing")
|COMMAND_TESTS = ("definition_public_catalog_lifecycle", "definition_public_history_projects_every_row",
~~~~

### `tests/graphql_definition_contracts/check.py`

~~~~diff
@@ -54,3 +54,3 @@ def unit():
|    suites = (("odin/definitiongraphql", ["odin/definitiongraphql/pure_test.odin"], 5, []),
-              ("odin/definitiongraphql/memoryhost", ["odin/definitiongraphql/memoryhost/contract_test.odin"], 12, []),
+              ("odin/definitiongraphql/memoryhost", ["odin/definitiongraphql/memoryhost/contract_test.odin"], 13, []),
|              ("odin/cmd/noko", command, 4,
~~~~

### `tests/graphql_public_sessions/check.py`

~~~~diff
@@ -54,3 +54,5 @@ TESTS = {
|        "public_children_break_ties_by_update_then_public_identifier",
-        "public_whole_selection_orders_by_public_identifier", "public_time_is_rfc3339_utc"]),
+        "public_whole_selection_orders_by_public_identifier", "public_time_is_rfc3339_utc",
+        "public_whole_reads_order_by_public_identifier",
+        "public_select_orders_all_by_identifier_and_children_by_placement"]),
|    "odin/cmd/noko": ("main", "web_sessions_", [
~~~~

### `tests/instance_graphql_legacy/check.py`

~~~~diff
@@ -19,2 +19,4 @@ sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
|import check_modes  # noqa: E402
+sys.path.append(str(Path(__file__).resolve().parents[1]))
+from private_scratch import private_scratch  # noqa: E402
|
@@ -140,3 +142,4 @@ def main():
|        binaries.append(work / mode / "noko")
-    fixtures = work / "journey"
+    # The catalog commands refuse a folder below one that others can write.
+    fixtures = private_scratch(work) / "journey"
|    fixtures.mkdir(mode=0o700)
~~~~

### `tests/knowledge_operations/check.py`

~~~~diff
@@ -91,2 +91,4 @@ def main():
|    for source in sorted(CLI.glob("*.odin")) + sorted(ENGINE.glob("*.odin")):
+        if source.name.endswith("_test.odin"):
+            continue
|        require("getenv" not in source.read_text(), f"{source.name} reads the environment")
~~~~

### `tests/memory_retention/cli_check.py`

~~~~diff
@@ -338,3 +338,2 @@ def index_cases():
|    check(proc.returncode == 77, f"rebuild stopped before commit {proc.returncode}")
-    ok(["get", *key_args(s, "a", "k1")], want=b"stopped")
|    # Any owned journal left by the crash keeps a read-only query Busy and untouched.
@@ -349,2 +348,6 @@ def index_cases():
|    check(disk(s) == before, "a refused query changed the store")
+    # A plain read opens for writing. It settles the journal and shows the committed state.
+    ok(["get", *key_args(s, "a", "k1")], want=b"stopped")
+    check(not os.path.exists(journal), "the journal survived a plain read")
+    fails(["query", *base(s), "--limit", "5"], 1, STALE)
|    # A committing writable operation recovers the journal and leaves the projection stale.
@@ -581,4 +584,2 @@ def crash_cases():
|    check(proc.returncode == 77, f"collection stopped {proc.returncode}")
-    ok(["get", *key_args(s)], want=b"base")
-    check(len(blobs(s)) == 3, "a stopped collection kept a partial deletion")
|    # Any owned journal left by the crash keeps a read-only dry run Busy and untouched.
@@ -593,3 +594,7 @@ def crash_cases():
|    check(disk(s) == before, "a refused dry run changed the store")
-    # A committing writable operation recovers the journal. It advances the generation,
+    # A plain read settles the journal and rolls the whole batch back.
+    ok(["get", *key_args(s)], want=b"base")
+    check(not os.path.exists(journal), "the journal survived a plain read")
+    check(len(blobs(s)) == 3, "a stopped collection kept a partial deletion")
+    # A committing writable operation leaves no journal. It advances the generation,
|    # so the old token is refused and the candidates are unchanged.
~~~~

### `tests/state_steps/check.py`

~~~~diff
@@ -328,4 +328,5 @@ def case_fresh(binary, scratch):
|    expect([r["count"] for r in b.outputs("list")] == [0], "no routine %r" % b.outputs("list"))
-    configs = {"routine-get": {"routineId": "r"}, "routine-update-status": {"routineId": "r", "status": "active"},
-               "routine-complete": {"routineId": "r"}, "routine-delete": {"routineId": "r"}}
+    absent = "0" * 31 + "1"  # a valid identifier that no routine has
+    configs = {"routine-get": {"routineId": absent}, "routine-update-status": {"routineId": absent, "status": "active"},
+               "routine-complete": {"routineId": absent}, "routine-delete": {"routineId": absent}}
|    for run_id, (op, config) in enumerate(sorted(configs.items()), 8):
~~~~

### `tests/task_command/GAPS.md`

~~~~diff
@@ -64,8 +64,2 @@ bounded loops. Everything else is refused with `task is not runnable`.
|
-* Fenced-owner recovery for `decide --reject` and `--rerun` is done by
-  `decide_recovering`, which only the CLI calls. `decide_task` does not recover,
-  so `run_store_closes_cancellation_and_recovers_fenced_owners`, which calls it
-  on a fenced attempt, is expected to fail until the recovery moves into
-  `decide_darwin.odin`. The decision writes are repeated in
-  `tasks_darwin.odin` until then.
|* `run` settlement uses its own narrower completion rule in
~~~~

### `tests/web_reads/cli.py`

~~~~diff
@@ -125,3 +125,3 @@ class World:
|        variables = {"input": {"identity": identity,
-                               "ifRevision": int(self.revision(store, identity, profile=profile, scope=scope)),
+                               "ifRevision": self.revision(store, identity, profile=profile, scope=scope),
|                               "configuration": {"environmentVariables": {
@@ -152,3 +152,3 @@ class World:
|            process.stderr.close()
-        check(b'"errors"' not in reply and b'"data"' in reply, "the patch was refused")
+        check(b'"errors"' not in reply and b'"data"' in reply, f"the patch was refused: {reply!r}")
|
@@ -403,3 +403,8 @@ def refusals(server):
|        expect(server.get(path), 404, API_404, what=path)
-        expect(server.get(path, method="POST", payload=b"{}"), 404, API_404, what=path)
+        # The instance writes own these POST routes. Without a matching origin
+        # they are refused before anything else, whether writes are on or off.
+        owned = path in ("/api/v1/instances", "/api/v1/instances/alpha/reload",
+                         "/api/v1/instances/alpha/executions/7/cancel")
+        status, code = (403, b'{"error":"invalid_origin"}') if owned else (404, API_404)
+        expect(server.get(path, method="POST", payload=b"{}"), status, code, what=path)
|    own = f"127.0.0.1:{server.port}"
~~~~

### `tests/web_settings/check.py`

~~~~diff
@@ -20,2 +20,4 @@ sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
|import check_modes  # noqa: E402
+sys.path.append(str(Path(__file__).resolve().parents[1]))
+from private_scratch import private_scratch  # noqa: E402
|
@@ -94,4 +96,7 @@ def main():
|
+    # The product refuses a store below a folder that others can write.
+    safe = private_scratch(work)
+
|    def private(name):
-        path = work / name
+        path = safe / name
|        path.mkdir(mode=0o700)
~~~~

### `tests/workdeliverables/check.py`

~~~~diff
@@ -60,3 +60,3 @@ def main():
|                       "--require", ROOT / "odin/workboard/store",
-                       *[a for a in shared if a != "vendor/hako"]])
+                       *shared[:-2]])
|    for source in sorted(PKG.glob("*.odin")):
~~~~

### `tests/workdeliverables/consumer/main.odin`

~~~~diff
@@ -176,3 +176,3 @@ board_version :: proc(e: ^Env) -> u64 {
|meta_for :: proc(i: int) -> []u8 {
-	text := fmt.aprintf(`{"kind":"localOnly","localOnly":{"kind":"scratch","path":"/p%d"}}`, i)
+	text := fmt.aprintf(`{{"kind":"localOnly","localOnly":{{"kind":"scratch","path":"/p%d"}}}}`, i)
|	return transmute([]u8)text
@@ -192,4 +192,5 @@ list_all :: proc(e: ^Env, f: wd.Fence) -> (items: [dynamic]wds.Item, why: wd.Rea
|		if r.reason != .None {
+			reason := r.reason
|			wds.list_release(&r, context.allocator)
-			return items, r.reason
+			return items, reason
|		}
~~~~

### `tests/workdeliverables/model/check.py`

~~~~diff
@@ -26,2 +26,4 @@ HAKO = ROOT / "vendor/hako/.raven/libhako_sqlite.a"
|SEEDS = 30
+INVARIANT = ("safe and visOf(cur).indices().forall(i => cur.rows[visOf(cur)[i] - 1].att == cur.b.att "
+             "and cur.rows[visOf(cur)[i] - 1].head == cur.b.head)")
|STEPS = 40
@@ -40,2 +42,9 @@ REACHED = [("record", "Ok"), ("record", "Foreign"), ("record", "Denied"), ("reco
|
+def require_steps(text):
+    """A full replay that applied no action proves nothing. A minimized trace may."""
+    found = re.findall(r"^replayed steps: (\d+)$", text, flags=re.M)
+    if len(found) != 1 or int(found[0]) == 0:
+        raise RuntimeError("the full replay applied no step:\n" + text[-1000:])
+
+
|def status(reason):
@@ -155,3 +164,3 @@ def main():
|        target = evidence / f"seed-{seed}.itf.json"
-        run(f"quint-seed-{seed}", ["quint", "run", MODEL, "--backend", "rust", "--invariant", "safe",
+        run(f"quint-seed-{seed}", ["quint", "run", MODEL, "--backend", "rust", "--invariant", INVARIANT,
|                                    "--max-steps", str(STEPS), "--max-samples", "1", "--seed", str(seed),
@@ -170,3 +179,3 @@ def main():
|            with log.open("x") as output:
-                result = subprocess.run(["quint", "run", str(mutant), "--backend", "rust", "--invariant", "safe",
+                result = subprocess.run(["quint", "run", str(mutant), "--backend", "rust", "--invariant", INVARIANT,
|                                         "--max-steps", str(STEPS), "--max-samples", str(MUTANT_SAMPLES),
@@ -185,3 +194,3 @@ def main():
|                                      f"-out:{binary}"])
-        run("replay-clean-" + mode, [binary, *traces], env=replay_env)
+        require_steps(run("replay-clean-" + mode, [binary, *traces], env=replay_env))
|        binaries[mode] = binary
@@ -193,2 +202,5 @@ def main():
|        shutil.copytree(BOARD, tree / "odin/workboard", ignore=shutil.ignore_patterns("proofs", "replay"))
+        # The board store shares its attempt rules and its durable writer with these.
+        for shared in ("odin/taskattempt", "odin/topics"):
+            shutil.copytree(ROOT / shared, tree / shared, ignore=shutil.ignore_patterns("proofs", "replay", "*.qnt"))
|        shutil.copytree(REPLAY, tree / "tests/workdeliverables/model", ignore=shutil.ignore_patterns("*.py"))
@@ -221,3 +233,3 @@ def main():
|
-    run("replay-clean-final", [clean, *traces], env=replay_env)
+    require_steps(run("replay-clean-final", [clean, *traces], env=replay_env))
|    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
~~~~

### `tests/workdeliverables/model/main.odin`

~~~~diff
@@ -55,3 +55,4 @@ Replay_State :: struct {
|	high:       u64,
-	vis:        string,
+	vis:        string, // borrows text
+	text:       strings.Builder, // owned, released by cleanup
|	consistent: bool,
@@ -85,3 +86,3 @@ decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Dec
|	v.cut = num(r, "cut") or_return
-	if v.meta > 3 || v.sstale > 2 || v.spay > 1 || v.sver > 1 || v.which > 8 || v.cut > 4 {return {}, bad("input outside the model")}
+	if v.meta > 3 || v.sstale > 2 || v.spay > 1 || v.sver > 1 || v.which > 9 || v.cut > 4 {return {}, bad("input outside the model")}
|	return v, nil
@@ -191,3 +192,3 @@ meta_for :: proc(m: u64) -> []u8 {
|	if m == 0 {return transmute([]u8)string(`{"kind":"localOnly"}`)}
-	text := fmt.aprintf(`{"kind":"localOnly","localOnly":{"kind":"scratch","path":"/p%d"}}`, m)
+	text := fmt.aprintf(`{{"kind":"localOnly","localOnly":{{"kind":"scratch","path":"/p%d"}}}}`, m)
|	return transmute([]u8)text
@@ -208,2 +209,5 @@ observe :: proc(s: ^Replay_State) -> bool {
|		case .Returned: s.phase = 4
+		case .Suspended: s.phase = 5
+		case .Interrupted: s.phase = 6
+		case .Cancelled: s.phase = 7
|		}
@@ -214,7 +218,11 @@ observe :: proc(s: ^Replay_State) -> bool {
|	defer wds.list_release(&r, context.allocator)
-	if r.reason != .None {return false}
+	if r.reason != .None {
+		// Compared like any other list, so a refused read is a divergence of its own.
+		s.vis = status_of(r.reason)
+		return true
+	}
|	s.high = r.high
-	text := strings.builder_make()
+	strings.builder_reset(&s.text)
|	for it in r.items {
-		fmt.sbprintf(&text, "%d,", it.seq)
+		fmt.sbprintf(&s.text, "%d,", it.seq)
|		if it.seq == 0 || it.seq > MAX_SEQ {
@@ -226,3 +234,3 @@ observe :: proc(s: ^Replay_State) -> bool {
|	}
-	s.vis = strings.to_string(text)
+	s.vis = strings.to_string(s.text)
|	return true
@@ -303,3 +311,6 @@ apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
|		s.status = status_of(r.reason)
-		if r.reason == .None && (r.seq == 0 || r.seq > MAX_SEQ) {return false}
+		unnumbered := r.reason == .None && (r.seq == 0 || r.seq > MAX_SEQ)
+		if !observe(s) {return false}
+		if unnumbered {s.consistent = false}
+		return true
|	case "list":
@@ -340,2 +351,3 @@ action_name :: proc(a: Action) -> string {return a.op}
|cleanup :: proc(s: ^Replay_State) {
+	strings.builder_destroy(&s.text)
|	if s.store != nil {wds.close(s.store)}
@@ -353,3 +365,6 @@ main :: proc() {
|	if code := q.run_cli(driver); code != 0 {os.exit(code)}
-	if runs == 0 || steps == 0 {os.exit(1)}
+	// A minimized trace may hold only the initial state. The gate requires steps
+	// of every full replay.
+	if runs == 0 {os.exit(1)}
+	fmt.println("replayed steps:", steps)
|}
~~~~

### `tests/workdeliverables/processes/check.py`

~~~~diff
@@ -85,3 +85,3 @@ class Rig:
|        self.lab = lab
-        self.b = hp.Board(lab, name, TOPIC)
+        self.b = hp.Board(lab, name, TOPIC, siblings=("deliverables",))
|        self.t, _ = self.b.task("deliver the report")
@@ -90,2 +90,5 @@ class Rig:
|        self.pending = self.fence()
+        # Before acceptance the parent is not confirmed.
+        self.record(1, fence=self.pending, code=1, outcome="denied", reason="denied")
+        require(not self.has_dir(), "a refused record created storage")
|        self.b.step("accept", REVIEW, self.t)
@@ -192,3 +195,5 @@ def journey(lab, label):
|        rig.obj(proc, "denied", reason)
-    rig.obj(rig.call(rig.args("deliverable-list", None, ["--write"]), b"", 1), "denied", "write_on_read")
+    proc = rig.call(rig.args("deliverable-list", None, ["--write"]), b"", 2)
+    require(proc.stdout == b"" and proc.stderr.startswith(b"noko work: usage: write options are not accepted by a read action\n"),
+            f"a read with --write: {proc.stderr[:120]!r}")
|    require(snap(rig.path) == before and not rig.has_dir(), "denials changed the directory")
@@ -199,4 +204,4 @@ def journey(lab, label):
|
-    # Before acceptance the parent is not confirmed.
-    rig.record(1, fence=rig.pending, code=1, outcome="denied", reason="denied")
+    # The fence of the pending delivery is stale once the parent is accepted.
+    rig.record(1, fence=rig.pending, code=1, outcome="stale_task", reason="stale")
|
~~~~

### `tests/workflow_library/check.py`

~~~~diff
@@ -21,2 +21,4 @@ sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
|import check_modes  # noqa: E402
+sys.path.append(str(Path(__file__).resolve().parents[1] / "launch_profiles"))
+import sources  # noqa: E402
|
@@ -222,3 +224,7 @@ def native_and_processes():
|        if require(len(built) == len(targets), f"{mode}: every binary builds"):
-            run(f"process-{mode}", ["python", "-B", "tests/workflow_library/process.py", *built])
+            # Only a reader built from the reader tree knows the synthetic earlier value.
+            tree = sources.reader_tree(RUN / f"reader-{mode}", extra=("tests/workflow_library/durable",))
+            readers = [sources.build(tree / package, RUN / f"reader-{name}-{mode}", f"-o:{mode}")
+                       for name, package in (("durable", "tests/workflow_library/durable"), ("noko", "odin/cmd/noko"))]
+            run(f"process-{mode}", ["python", "-B", "tests/workflow_library/process.py", *built, *readers])
|
~~~~

### `tests/workflow_library/process.py`

~~~~diff
@@ -3,3 +3,3 @@
|
-usage: process.py INSPECT DURABLE DURABLE_DRIVER NOKO NOKO_DRIVER
+usage: process.py INSPECT DURABLE DURABLE_DRIVER NOKO NOKO_DRIVER READER_DURABLE READER_NOKO
|
@@ -20,5 +20,5 @@ from pathlib import Path
|
-if len(sys.argv) != 6 or not all(os.path.isabs(a) for a in sys.argv[1:]):
-    sys.exit("usage: process.py INSPECT DURABLE DURABLE_DRIVER NOKO NOKO_DRIVER")
-INSPECT, DURABLE, DRIVER, NOKO, NOKO_DRIVER = sys.argv[1:]
+if len(sys.argv) != 8 or not all(os.path.isabs(a) for a in sys.argv[1:]):
+    sys.exit("usage: process.py INSPECT DURABLE DURABLE_DRIVER NOKO NOKO_DRIVER READER_DURABLE READER_NOKO")
+INSPECT, DURABLE, DRIVER, NOKO, NOKO_DRIVER, READER_DURABLE, READER_NOKO = sys.argv[1:]
|ROOT = Path(__file__).resolve().parents[2]
@@ -459,3 +459,3 @@ def case_historical_routes():
|    saved_argv, saved_path = sys.argv, list(sys.path)
-    sys.argv = ["check.py", NOKO]
+    sys.argv = ["check.py", READER_NOKO]
|    sys.path.insert(0, str(ROOT / "tests" / "launch_profiles"))
@@ -477,3 +477,3 @@ def case_historical_routes():
|        for args in (hf.status_args(c, rid), hf.resume_args(c, rid)):
-            r = hf.invoke(NOKO, args)
+            r = hf.invoke(READER_NOKO, args)
|            check(r.returncode == 0 and r.stdout.startswith("{"),
@@ -492,3 +492,3 @@ def case_historical_routes():
|            what = f"typed resume of a historical run, expected={expected} grant={bool(supplied)}"
-            r = run(DURABLE, ["resume", str(c.store), str(rid), expected, *(supplied or ["-"])])
+            r = run(READER_DURABLE, ["resume", str(c.store), str(rid), expected, *(supplied or ["-"])])
|            lines = records(r, what)
~~~~

### `tests/workhandover/processes/check.py`

~~~~diff
@@ -182,4 +182,6 @@ class Board:
|
-    def __init__(self, lab, name, topic="topic:handover"):
+    def __init__(self, lab, name, topic="topic:handover", siblings=()):
|        self.lab, self.topic = lab, topic
+        # Stores of other owners in the same directory. A board edit leaves them alone.
+        self.siblings = frozenset(siblings)
|        self.path = lab.new_store(name)
@@ -302,3 +304,4 @@ class Board:
|            require("board.img" in after and leftover <= set(before) and all(
-                n.startswith("board.stage.") and stat.S_ISREG(after[n][0]) and after[n] == before[n] for n in leftover),
+                (n in self.siblings or (n.startswith("board.stage.") and stat.S_ISREG(after[n][0])))
+                and after[n] == before[n] for n in leftover),
|                f"unexpected directory entries {sorted(after)}")
~~~~

### `tests/worktree/check.py`

~~~~diff
@@ -35,2 +35,9 @@ TOPIC = "topic:demo"
|
+def require_steps(text):
+    """A full replay that applied no action proves nothing. A minimized trace may."""
+    found = re.findall(r"^replayed steps: (\d+)$", text, flags=re.M)
+    if len(found) != 1 or int(found[0]) == 0:
+        raise RuntimeError("the full replay applied no step:\n" + text[-1000:])
+
+
|def main():
@@ -143,3 +150,3 @@ def main():
|    run("replay-build-clean", ["odin", "build", replay, "-vet", check_modes.tool(), f"-out:{clean}"])
-    run("replay-clean", [clean, *traces], env={"RAVEN_RUN_DIR": str(work)})
+    require_steps(run("replay-clean", [clean, *traces], env={"RAVEN_RUN_DIR": str(work)}))
|    for mutant, (_, field) in CONTROLS.items():
@@ -164,3 +171,3 @@ def main():
|        summary.setdefault("controls", {})[mutant] = {"trace": failing.name, "minimized": str(minimized.relative_to(ROOT))}
-    run("replay-clean-final", [clean, *traces], env={"RAVEN_RUN_DIR": str(work)})
+    require_steps(run("replay-clean-final", [clean, *traces], env={"RAVEN_RUN_DIR": str(work)}))
|    summary["coverage"] = {"witnesses": witness_count, "seeds": SEEDS, "steps_per_seed": STEPS}
@@ -308,3 +315,6 @@ def journey(c):
|    c.edit("status", str(b), "todo", str(rev_b), code=1, reason="unsatisfied_dependency")
-    c.edit("unblock", str(b), str(rev_b), code=1, reason="unsatisfied_dependency")
+    # Only a blocked task can be unblocked, and its prerequisites still gate it.
+    c.edit("unblock", str(b), str(rev_b), code=1, reason="illegal_transition")
+    c.edit("status", str(b), "blocked", str(rev_b))
+    c.edit("unblock", str(b), str(c.revision(root, b)), code=1, reason="unsatisfied_dependency")
|    # Finish the leaf then the middle. A Done bridge still gates through to the leaf.
@@ -322,3 +332,3 @@ def journey(c):
|    c.edit("depend", str(b), str(g), expected=1, code=1, reason="stale_version")
-    c.edit("depend", str(b), str(g), grants=False, code=2)
+    c.edit("depend", str(b), str(g), grants=False, code=1, reason="denied_profile")
|    c.edit("depend", str(b), str(g))
~~~~
