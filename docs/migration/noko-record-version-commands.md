# Workflow record versions

First design only. Require explicit approval from read-only design review before edits to code.
All gates remain open. Use Rust `a5e62e1aa6e2420f1a24de437dcba95ebf516340` for the
catalog, maintenance parser, memory handler and store history decisions.
Keep the local format and limits in [Workflow memory records](noko-memory-records.md).

## Ownership and dispatch

* Leave `odin/cmd/noko/main.odin` intact. Extend `memoryrecordcli.route` and its existing
  parser, flag set width, help and error mapping. For shared `history` use the same
  complete two-grammar decision as `update`. Preserve raw standalone help.
  Require exactly one successful parse. Reject mixed input before IO. Never retry
  after dispatch. Preserve all seven record verbs and raw key and scope operations.
* Keep typed requests, snapshot validation, rendering and pure transition decisions in
  `odin/memoryrecords`. Reuse its JSON codec, record writers and append arithmetic.
  Decode the snapshot envelope separately from payload limits. A valid maximum-depth
  or maximum-size payload must still round trip inside a larger record.
* Keep private path checks, bound SQL, handles and transactions in `memoryrecords/store`.
  Recheck public inputs. Use pinned Hako SQLite only. Add no schema or parallel store.
  Borrow argv through return. Copy columns before stepping. Destroy partial allocations,
  finalize statements, roll back pending writes and close handles on every exit.
  Return the existing caller-owned result with its cleanup operation.

## Accepted commands

Require `noko memory VERB ID --memory-root DIR --record-id R` in every case.
Use exactly one positional memory ID and the existing private absolute root rules.
Require explicit root even where Rust relied on the app default and omitted the flag
from the catalog. Accept reordered flags and nonempty attached values. Keep local
singleton rejection and canonical positive decimal integers through
`M = 9223372036854775807`. Apply the existing text, list and argv bounds.

| Verb | Additional arguments |
| --- | --- |
| history | Optional `--before-version B` and `--limit L` from 1 through 1000, default 30 |
| show-version | Require `--version V` |
| restore-version | Require `--version V --expected-head-version H` |
| undo, redo | Require `--expected-head-version H`. Allow `--output json` |
| retire-history | Require `--workflow-id W --node-id N --tag T --expected-head-version H --through-version K`. Allow repeated tags and bare `--dry-run` |

Reject all other combinations including `--diff-against`, `--history-retention`,
`--output text` rejected by the outer parser, valued booleans and scope filters
outside retirement. No implicit home, stdin, file reads or aliases. Help exits 0
without dispatch. Syntax, missing values and malformed numbers exit 2 before IO.
For a parsed retirement with incomplete selectors or relative root return runtime
failure 1 before opening. Store failures exit 1. Preserve the history limit range
failure as a runtime error for parsed unsigned values outside 1 through 1000.
Emit bounded stderr and no success bytes on refusal. Include
`history head version conflict` on stale input.

Success exits 0 with empty stderr and one compact JSON line. Show, restore, undo
and redo emit fields in order `version revision record`. Use `write_record` with
`recordId memoryId workflowId nodeId registeredAt tags relatedRecordIds files payload`.
History wraps the array in `versions` and sorts all object keys recursively,
including `record revision version` and the existing sorted record form.
Keep null nodes, canonical payloads, array order and duplicates. Every returned
snapshot carries the subject's revision at read or after transition.
Retirement returns only the integer field `retired`.

## Durable invariant

Use only existing private record databases. Keep directory locking, privacy,
identity, header, exact schema, index and foreign key checks. Refuse absent,
unknown, corrupt, raw v1 entry and Rust v7 or v8 layouts without creation or repair.
The local record schema itself has user version 1. Verify the full format.
No migration, snapshot bridge, pinning, GC or unscoped retirement.

Within one transaction resolve the visible record by database identity and R.
The trusted local root owner selects the subject. Rust supplies no independent
caller workflow for navigation. Bind workflow, nullable node and registration
to the live row. Check any typed caller constraints. Require exact agreement
on those fields and both IDs in every consumed snapshot. Validate canonical
round trips, row bounds and same-workflow links. Reject missing subjects,
malformed rows, dangling edges and inconsistent heads. Never infer authorization
from historical tags. Keep other subjects, identity counters and access rows intact.

In `heads` require `1 ≤ current ≤ last ≤ revision ≤ M`. Each retained version
lies in `[1,last]` with null parent or a smaller retained parent for R.
The current `versions.record` must equal the sorted serialization of `records`.
Last is the allocation high water mark even after deletion.

* Use a read-only connection and one read transaction for history and show.
  Filter by R and exclusive `version < B` before descending numeric order and limit.
  Include branches. An exhausted page is empty. Show requires an exact retained row.
  Check byte sums before copying and enforce the 16,000,000 byte output cap.
* For every mutation including preview use one `BEGIN IMMEDIATE`. Revalidate
  and compare H to current before selecting a target. A return to the same version
  satisfies the Rust fence even with a later revision. Guard head writes with
  the full observed state. Check affected counts and postconditions before commit.
* Undo follows only the stored parent. Redo chooses the greatest retained version
  whose parent equals current for R. Missing targets fail. Move current to the
  target and increment revision once. Preserve last and all snapshots.
* Restore copies retained V even if current. Append at `last + 1` with old current
  as parent. Set current and last to that fresh version and increment revision once.
  Check each increment against M before arithmetic. Apply the entire selected
  payload, tags, related IDs and files with the visible row and its SQLite indexes
  in the same transaction. Preserve IDs, owner, node and timestamp on all moves.
* Retirement requires exact current W and non-null N plus membership of every
  requested tag in current tags. Extra stored tags are allowed. Count only R's
  retained versions at most K excluding current. Preview performs no DML.
  For execution clear only surviving parent pointers into that deletion set,
  then delete exactly the counted rows with foreign keys enabled. Preserve all
  surviving content and counters. A detached row remains readable and restorable.
  Undo stops at its null edge. Never reconstruct or skip a retired parent.

Buffer success before commit. Any validation, allocation, SQL or commit failure
must leave no partial transition. Report post-commit output failure distinctly.
Check signed lengths before conversion to C sizes.

## Executable acceptance

Run each verb and flag through fresh real Noko processes in debug and `-o:speed`.
Compare exact output, diagnostics and status. Independently inspect SQLite before
and after reopening. Account separately for access rows created by ordinary loads.

1. Adapt `memory_catalog_operations_execute` and `history_restores_moves_and_checks_revision`.
   Capture save IDs. Change links, duplicate tags, files and nested payloads.
   Assert undo to 1 at revision 3, redo to 2 at 4 and restore 1 as 3 at 5.
   Verify load, search, tags and related IDs after each move. Include clear,
   replacement, null, maximal accepted payloads and restore of current.
2. Branch from 1 to children 2 and 3 with 4 under 3. Undo twice from 4.
   Redo must select 3. Interleave another record. Adapt
   `history_applies_before_bound_before_limit` with 1100 consistent versions.
   Before 4 with limit 2 yields 3 then 2. Check empty pages and limit boundaries.
3. Adapt `memory_retirement_enforces_complete_scope_atomically` and
   `pruning_newer_versions_never_reuses_version_numbers`. Omit and mismatch each
   selector, including one bad tag among matches. Compare dry-run bytes and counts,
   execute, repeat for zero, check detached survivors and foreign keys. Retire
   version 2 while at 1 then update to 3. Refuse show and restore of 2.
4. Reproduce `memory_head_conflict_is_runtime_failure`. Race two restores with
   the same H on one fixture. Require one commit and one conflict. Check stale
   moves and retirement, concurrent coherent reads and unchanged unrelated rows.
   Probe raw collisions, help, duplicate flags, invalid attached values, zero,
   negatives, overflow, exhausted counters, wrong identity, owner, node, links,
   broken snapshots, unsafe paths and schema drift. Assert zero opens on bad argv.
5. Inject allocation, step, projection, edge removal, commit and output failures.
   Compare full durable state on refusal. Use fatal allocation tracking on both
   paths. Compile independent public consumers and negative private imports.
   Run the package dependency helper before and after. Keep policy free of CLI,
   store, providers and FFI. Check linked Hako and vary IDs, clocks and branch
   numbers to expose hardcoded answers.

## Proof and integration gates

Use warning-free pinned Lean 4.36.0 with no proof escapes. Define executable
transitions on bounded naturals with the guards above. Prove stale refusal is
identity, undo strictly decreases and a structurally recursive child scan returns
none exactly when empty or the greatest direct child. Prove fresh append and
revision increments stay within M or refuse unchanged. Run boundary vectors
against Odin separately. These results do not establish SQLite atomicity.

Model two subjects, owners, ordered projections, retained edges, counters,
reads, branching, scope, preview, deletion and rollback in stateful Quint.
Record operation and inputs after each step starting with `init`. Require seeded
witnesses for every decision and refusal. Replay decoded inputs through public
production decisions from independent state. Compare complete state, outcomes,
pages and counts at every step. Require mutants using revision as H, global max,
current plus one, partial projection, any-tag matching or destructive preview
to diverge at their intended steps. Preserve seeds and minimize failing regressions.

Add only `verify:record-versions` once to the `test` dependencies in `mise.toml`.
Reuse pinned Raven, Odin flags and Hako builds. Preserve all prior tasks, tests,
proofs, operator descriptors, Sonnet 5.6 and gitlinks. No Turso or fallback tools.
Resolve the AGENTS build root before changing HOME. Use its private run for
tool scratch. Keep fixture HOME, XDG, temporary data and databases in a fresh
private Raven run under `.raven`. Separate binaries, traces and scratch.
Clean only owned files. Use synthetic offline data only. No real workspaces,
credentials, providers, UI, services or network.

Verification owns the supplied diff, Odin vet, integration preview and proof
checks followed by `mise run --jobs 1 verify:record-versions ::: verify:memory-records ::: verify:memory-history`.
The coordinator owns integrated `mise run test`. Require final exit statuses
and complete log paths. Missing prerequisites, skipped cases and incomplete
logs leave acceptance open.

## Integration notes

* `odin/memoryrecords/versions.odin` holds the decisions and snapshot decoding.
  `store/versions_darwin.odin` holds the SQL. The CLI change stays inside
  `odin/memoryrecordcli`. `main.odin` and the schema are unchanged.
* `store.Error` appends `Conflict` and `Scope`. `mr.Verb` appends six verbs.
  A lane that switches over either type must handle the new cases.
* The unit tests live in `tests/memory_versions/unit`. The unit counts of
  `verify:memory-records` stay unchanged.
* A bare `noko memory history` keeps the raw diagnostic.

## Known gaps

* `history` and `show-version` open read-only. A hot journal left by a crash
  makes them refuse until a write-capable command recovers the database.
* Counter exhaustion and corrupt rows have no Quint witness. Lean, unit vectors
  and CLI fixtures cover parts of them.
* Fault builds cover commit, exit before commit, projection and edge removal.
  They do not inject SQL step or allocation failures inside the version queries.
  The consumer injects a result allocation failure for undo only.
* Bad argv cases use an absent root as the proxy for zero store opens.
