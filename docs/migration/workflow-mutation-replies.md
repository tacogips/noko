# Direct workflow mutation replies

## Finding and boundary

P1 confirmed by source inspection at `ffe3349f6`. A successful catalog call
can be followed by a failed allocation and exit 0. The invariant for both
verbs is that only a complete reply may reach stdout. Failure to construct
it after publication means exit 1, zero stdout bytes and one committed
mutation. The caller must be able to distinguish this from a rejected edit.

I checked the parent of the Rust removal (`a7ad603a4^`, `a5e62e1aa`).
In `src/commands/workflow/lifecycle.rs`, `Lifecycle::execute` checks the
replacement ID, invokes `update_user_workflow` through the orphan-claim
retry and records the definition version before printing the returned
record. Version recording can fail after the update and returns failure
without a success line. Delete prints only on `Ok(())` from the wrapped
`delete_user_workflow`. Both use sorted JSON or the ID with `println!`
before returning success. This establishes the reply shape and ordering.
Rust provides no recoverable allocator failure protocol here.

In `crates/core/noko-store-sqlite/src/workflows/claims.rs:386–460` the
immediate transactions check user writability. Update checks the optional
revision, increments with overflow checking, writes assets and rereads the
row. Delete checks active-session pins and physically removes the row.
Keep Odin's atomic definition history and sequenced tombstone. Porting the
SQL deletion, separate version write or retry would change the contract.

In `odin/cmd/noko/workflow_cli_darwin.odin`, `run_update` has already
published when it clones the digest without checking the error.
`run_delete` has already applied the change and released the receipt.
See `odin/catalog/definition_cli_darwin.odin` (`publish_definition_cli`),
`apply_darwin.odin` (`apply_expected_active`, `commit_publication`) and
`decision.odin` (next sequence and live bit). Both host paths unconditionally
return code 0 from formatting. In `odin/workflowcli/format.odin` the two
builders can lose writes, resume after a refusal and expose a partial or
empty string. A nonempty JSON reply can even have an empty digest.
`pdfcli.write_all` can successfully write exactly those wrong bytes.
The builder view also loses the capacity needed for general allocator
cleanup via `release_output`.

## Minimal repair

Keep the public string-returning functions and add checked siblings in
`odin/workflowcli/format.odin`, following `format_list_checked`.

```odin
format_updated_checked :: proc(item: Item, output: Output, a: mem.Allocator) -> (string, bool)
format_deleted_checked :: proc(id: string, output: Output, a: mem.Allocator) -> (string, bool)
format_updated :: proc(item: Item, output: Output, a: mem.Allocator) -> string
format_deleted :: proc(id: string, output: Output, a: mem.Allocator) -> string
```

Each old entry delegates to its checked sibling and returns the string
(empty on failure). Keep one rendering body per verb. Borrow all inputs
through the call. Use a local `Latch{parent = a}`, builder over
`latch_allocator(&latch)` and deferred destruction of the local builder
while the latch lives. Converge text and JSON at the same finish point.
If latched, return `"", false`. Otherwise clone the finished view with
`a`, check the clone error, and publish only the exact owned string on
success. Never return builder storage or infer success from length.
The caller releases once with `release_output(text, a)` or reclaims the
command arena after use. No latch pointer escapes. Keep the existing
escaping, boolean and decimal writers and non-Json fallback.

For ID Demo, active true and revision 2 the exact JSON lines are below.
D stands for all 64 lowercase hex digits of the published digest.

```json
{"active":true,"digest":"D","id":"Demo","revision":2,"workflow_id":"Demo"}
{"deleted":true,"id":"Demo","workflow_id":"Demo"}
```

Append exactly one LF to each object. Both text modes emit `Demo\n`.
Use the existing record's active bit (including false), the target ID
and the publication result's revision and digest. Never predict the
revision, substitute a history version or reread a possibly newer head.

In `odin/cmd/noko/workflow_cli_darwin.odin` keep
`workflow_cli_main :: proc(args: []string) -> int` as the production entry.
For deterministic host testing let it delegate with nil to a package-private
`workflow_cli_main_with_reply :: proc(args: []string, override_allocator: Maybe(mem.Allocator)) -> int`.
Keep arena creation and cleanup in that body. Resolve the optional allocator
to the command arena by default. Append `reply: mem.Allocator` after
`a: mem.Allocator` in the file-private `run_update` and `run_delete`,
keeping their `(output: string, code: int)` returns. Only post-success
reply construction uses this allocator. The test owns its backing arena
and failure counter through command return. No global switch, environment
hook, generic writer or mock publication.

* For update JSON, use a local `[64]u8` and borrow
  `hex_digest(buffer[:], result.digest)` through the checked call, keeping
  the buffer in scope. This removes the fallible digest clone entirely.
  Text needs no digest. Leave `workflow_cli_digest_text` and its list,
  show and transfer callers unchanged.
* Call the checked formatters only after catalog success. Preserve history
  cleanup and release the delete receipt exactly once before rendering.
  On false or unexpectedly empty output return an empty string and
  `workflow_cli_say` of a static bounded message such as
  `workflow update committed but reply unavailable. Check noko workflow show`
  or `workflow delete committed but reply unavailable. Check noko workflow list`.
  No input interpolation, second rendering, rollback, retry or compensation.
  Keep storage errors including unknown commit outcomes on their existing
  paths. Never label them committed.
* Preserve the nonzero return before stdout with deferred owner/root cleanup.
  On success retain quarantine, checked owner close including retained-owner
  cleanup, checked root close, SIGPIPE handling and the single final
  `pdfcli.write_all`. A failed close suppresses output. A failed write
  returns 1 and leaves the mutation intact. A sink can already have accepted
  a prefix on I/O failure. The zero-byte guarantee applies before writing.

Keep dispatch, removed flags and usage exit 2, text/json only, scope and
origin handling, positive update-only expected revision, bounded file/stdin
and definition checks before opening storage, existing-root policy, package
lookup and ambiguity rejection. Preserve minimal rights, authored ID,
live/user/claim checks, history cursor, named revision recheck inside the
transaction, fresh request IDs, actor/reasons, and delete's authority/ID/
sequence snapshot and pin fence. No changes to catalog, shared sinks,
traversal, visibility, transfer, parser, imports or model code.

## Required evidence before acceptance

1. Extend `refused_allocations_never_shorten_a_rendering` in
   `odin/workflowcli/latch_test.odin`. Sweep each real allocation and resize
   (including non-zeroed modes) once through the first clean run for both
   verbs and modes. Force growth with long escaped input, including quotes,
   backslashes, controls and UTF-8 at the formatter boundary. Require
   `"", false` even on a single middle refusal followed by successful
   writes, and on final clone failure. Require byte equality on clean runs,
   full digest, both active values, multi-digit revision and LF. Exercise
   wrappers too. Use size-checking, freeing storage for ownership controls,
   release successful outputs with the originating allocator and require
   no outstanding builder or output on any path. Keep all earlier sweeps.
2. In `odin/cmd/noko/workflow_cli_darwin_test.odin`, call a focused helper
   from the selected `workflow_cli_maps_errors_to_distinct_refusals` test,
   retaining its assertions. Use an isolated child with private HOME,
   configured roots, synthetic files and captured stdout/stderr. Keep
   process descriptors and environment isolated from concurrent tests.
   Invoke the real command body with a counting, fail-on-Nth allocator
   backed by a separate arena. Use a fresh seeded catalog per ordinal,
   verb and mode. Prove the refusal fired, exit 1, empty stdout including
   no LF, and the specific committed diagnostic. Require a clean terminating
   run with exit 0 and exact bytes. In particular the first JSON allocation
   failure must never yield an empty digest. Compare clean digest against
   independently known source bytes. A stub returning false cannot establish
   these properties.
3. After each run close and reopen independently. Compare durable heads,
   history and receipts with the baseline. Update must advance once, retain
   activation, publish the exact replacement and digest and preserve the
   prior version. Retry with the old named revision must conflict without
   another write. Delete must leave one next-sequence non-live head with
   history retained, hidden from list/show. Repeat delete and update of the
   tombstone must report missing with unchanged state. Exercise a closed
   stdout pipe separately for each mutation and verify exit 1 and the same
   persistence. The existing process gate closes stdout for list/show only.
4. With failure armed require zero reply allocations, empty stdout and
   unchanged durable state on pre-publication denials. Cover stale revision,
   ID mismatch, missing, claimed/package and ambiguous targets. Preserve
   rights, stale snapshot, pin, storage conflict and usage controls at
   their existing layers. Check original diagnostics and exit codes.
   No live services or real user stores.

`tests/workflow_cli/check.py` runs the pure suite unfiltered with exactly
seven expected names and selects five catalog and twelve command tests.
`native_tests.clean` checks exact names, terminal states and summary.
Use helpers under the counted tests so new coverage runs without changing
validation tools. Keep child output out of the runner's summary. Retain
the full gate log and its reported `definition-edits.*` directory under
`RAVEN_RUN_DIR`, including `unit-workflowcli-none` and `unit-noko-none`
logs, actual exit statuses, commit and mode. Record child results separately
from runner success. Missing or incomplete logs leave acceptance open.

Coordinator verification remains pending. Require vetted package and host
checks, fatal bad-memory tests, safety, package boundaries, importer tests
(catalog, command and workflowconvert), legacy workflow CLI, operator gaps
and affected definition/catalog gates. Preserve check modes, release-only
speed coverage and final integration suite. Keep WorkflowCli Lean evidence,
the existing Quint bounds, all six witnesses, current consumer replay and
four mutants. These cover decisions, not allocation or stdout. This change
adds no transition or exact algorithm requiring a new model or theorem.
No implementation, compilation, tests or formal execution in this design.
