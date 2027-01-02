# Confirmed session directory

First design only. Require explicit approval from independent read-only design
review before implementation. Keep the gate open until evidence is complete.

## Historical contract

Use Rust revision `a5e62e1aa6e2420f1a24de437dcba95ebf516340`.
The bindings in `crates/core/noko-surface/src/catalog_rows.rs` map as follows.
The last column names planned consumer files under `odin`. Record the actual
files, symbols and regression cases here after implementation.

| Old ID | Binding | Consumer |
| --- | --- | --- |
| Cli.session.list | session.list | `runhost/session_directory_cli_darwin.odin` |
| Cli.session.latest | session.latest | `runhost/session_directory_cli_darwin.odin` |
| GraphQl.session.list | session.list through Query.workflowSessions | `cmd/noko/session_directory_server_darwin.odin` |

`src/commands/session.rs` checks options. The list branch in
`src/commands/session/inspect.rs` filters before descending creation time
and truncation. Preserve its unusual latest output distinction below.
The catalog accepts scope but that branch does not filter on it.
`crates/core/noko-session/src/model.rs` defines six snapshot states.
`crates/services/noko-graphql/src/session_views.rs` requires Read and
passes viewer scope to the JSON list provider. The host in
`src/composition/graphql_views/sessions.rs` restricts snapshot loading by
owner. Its sibling `tests.rs` checks newer matching rows and isolation of
foreign and unowned rows. Do not infer SQLite owners from native IDs.
The catalog also names the noko-workflow-run skill. This change covers
only the two native commands and the local query.

## Implemented files

| Old ID | Symbols under `odin` | Regression cases |
| --- | --- | --- |
| Cli.session.list | `session_directory_main` in `runhost/session_directory_cli_darwin.odin` | `tests/session_directory/check.py` `main_cases`, `usage_cases`, `refusal_cases` |
| Cli.session.latest | the same entry with the latest operation | `check.py` `main_cases`, `boot_cases`, `empty_cases` |
| GraphQl.session.list | `session_directory_serve_main` and `directory_resolve` in `cmd/noko/session_directory_*_darwin.odin` | `session_directory_server_darwin_test.odin` and `check.py` queries |

`runhost/session_directory_darwin.odin` owns the confirmed read.
`sessiondirectory/sessiondirectory.odin` owns the pure decisions.
`runstore/local_darwin.odin` adds the local volume check. The dispatch hooks
are one line in `session_main` and one loop in `cmd/noko/main.odin`.

Equal monotonic starts are covered by native tests with an injected writer
clock. The process tests use native clocks and a driver build for a second
boot. Allocation, IO, membership and root replacement faults are injected in
native tests. ACL refusal and client disconnect run against real processes.
Wrong owner refusal and replacement of one file while it is being read have no
dedicated case.
Window, review and family runs have no equivalent confirmation here, so a
store that holds one is refused as a whole. Monitored runs and model or profile
runs have no dedicated case in this gate.

## Public decisions

Accept these Darwin forms. Keep the store operand first. Allow each
remaining CLI pair once in any order.

```text
noko session list --store ROOT [--workflow ID] [--status S] [--limit N] [--after ID64] [--scope local] [--output json|table]
noko session latest --store ROOT [--workflow ID] [--scope local] [--output json|table]
noko workflow serve --session-directory --store ROOT --once
```

```graphql
type Query {
  workflowSessions(workflow: String, status: String, limit: Int, after: String): [SessionSummary!]!
}
type SessionSummary { sessionId: String!, workflowId: String!, status: String! }
```

Use a typed selection over the same safe CLI rows. Null optional arguments
mean omitted. Scope is always the launching effective user's one private
local store. No implicit home, project lookup, owner override, admin mode,
remote setting or query path. Reject other scopes and unsupported flags,
including latest status and limit. Require status root spelling, canonical
positive decimal u64 cursors and canonical decimal limits from 0 through
64, default 10. Reject overflow, signs, leading zeroes, repeats and extras.
Validate workflow with the local workflow ID grammar and 128 byte bound.
Match the exact case-sensitive top-level ID from the verified stored plan.
Different definitions with that ID match. Never use a path, nested node,
run number or digest as its name.

Project only the decimal run ID string, workflow ID and closed status.
Use the confirmed terminal cause. Map Succeeded to `completed`, Cancelled
to `cancelled` and all other known terminal failures to `failed`. Map None
to `nonterminal`. Reject unknown causes. Accept exactly these four wire
values as filters. Refuse created, running and suspended because a receipt
alone cannot distinguish them. Never infer liveness, outcome from the last
step, or wall time from file metadata. Omit snapshot bodies, prompts,
history, result values, boot IDs, paths, credentials and unrelated fields
from responses, diagnostics and logs.

For a successful scan let M be all confirmed rows satisfying both filters.
Within one boot order by header start_ms descending then numeric run ID
ascending. This is monotonic start order. The store lacks Rust created_at.
For multiple boots keep list deterministic by grouping on verified boot
bytes ascending before that order. This grouping carries no time meaning.
Refuse latest across multiple matching boots as unavailable. Otherwise
latest equals the first matching list row or empty. Apply after exclusively
by locating that ID in ordered M. Fail unavailable if absent. Take the
requested prefix of the suffix, even for zero. Continue with the last ID
until empty. Guarantee exact concatenation for unchanged inputs. Each call
reads afresh and promises no global snapshot or rollback detection.

Emit compact LF-terminated JSON in schema field order. Default to an array
for both commands. Explicit JSON latest emits one object or null. Table
prints `SESSION\tWORKFLOW\tSTATUS\n` then one tab-separated line per row
with title-case status. Empty table has only its header. Success exits 0
with empty stderr. Before IO reject usage with exit 2 and
`noko session: error: usage\n`. Read, capacity or projection failure exits
1 with `noko session: error: directory unavailable\n`. Both leave stdout
empty. Stage the whole response before writing. Report write failure with
exit 1 and the existing session write diagnostic. A short write may escape.

## Ownership and visibility

* Put the pure typed filter, order, page and latest decisions in
  `odin/sessiondirectory`. Share them between production and replay without
  importing storage, cmd, GraphQL or providers. Keep all filesystem work
  in new Darwin files in `odin/runhost`. Expose one synchronous
  `session_directory(root, request, allocator)` returning an inline owned
  page or a zero page and reason. Validate typed calls too. Borrow inputs
  only during the call. Copy IDs into bounded rows. Check all allocations,
  counts and conversions. Zero unused slots. Wipe source scratch, release
  plans and free temporary storage with the same allocator on every exit.
* Pin ROOT with `fs_darwin.odin` walk_root. Require exact spelling, private
  ACL, effective UID, mode 0700 and local filesystem even when empty.
  Enumerate relative to the pinned descriptor. Bound all non-dot entries
  at 4096 and distinct run candidates at 256. Fail on overflow or iteration
  error. Pair exact nonzero 16 lowercase hex run names with their h-
  counterparts. Reject duplicates, malformed reserved names and orphans.
  Ignore unrelated entries without opening them. Names only locate candidates.
  Recheck root path, device, inode, privacy and membership before release.
* Reuse the private confirmation sequence in
  `runhost/session_read_darwin.odin` against that same pinned root.
  Share private helpers as needed. Preserve existing callers. Require
  no-follow named descriptor checks, session_pair_verified, policy and
  receipt binding, Plan_1 pin or derived manifest as applicable. Use
  `runstore/committed_darwin.odin` committed with durable false and the
  final host check. Require session_stream_matches for header, identity,
  revision, digest and terminal. Keep existing stream bounds. Never accept
  staging bytes or repair receipts. Fail the whole request on any unsafe,
  missing, stale, corrupt or unsupported candidate, even beyond the page.
* Pin private host source under the same checks. Bound by flowrun.MAX_INPUT_BYTES.
  Verify its digest against identity.definition. Follow the binding-specific
  reopen checks in `runhost/execute.odin` and `binding_plan.odin`, including
  admit_or_question, issue ceiling and check_admitted_pin where applicable.
  Extract the decoded workflow ID only after validation. Use the existing
  derived checks for children. Never reinterpret a distinct journal family
  such as window as an ordinary run. Refuse formats without equivalent
  confirmation. Recheck source bytes and named binding at final validation.
  Close each candidate before advancing. Assume cooperating private writers.
  Each row is confirmed at its own read. No writer lock, sync, index,
  recovery, execution, provider initialization or result materialization.

## Reachability and admission

Limit dispatch edits to `odin/runhost/session_darwin.odin` session_main
and `odin/cmd/noko/main.odin` workflow serve routing. Reserve the explicit
profile and reject mixtures with catalog, runtime, views, control, models,
grants or file operands before stdin, bind or store access. Exit 2 on bad
launch. Preserve existing help, unrelated paths, dependencies and settings.

Follow `odin/cmd/noko/runtime_models_darwin.odin`, Oneshot and runtimesession.
Read a fresh synthetic test bearer through the existing non-tty protocol
in tests. Require 64 lowercase hex bytes, LF and EOF. Announce only the
ephemeral IPv4 loopback URL. Consume one attempt including denial or disconnect.
Require exact Host and bearer. Identity failure returns 401 without data.
Use pinned odin-graphql mount and execute_json with runtime limits and one
root. Validate the document, selected operation, variables, directives,
fragments and actual field behind aliases. Permit only the identified
read principal and Query.workflowSessions. Reject mutations and extra roots.
Skipped selections perform zero reads. Preserve engine validation errors.
Check coerced arguments before dispatch. Invalid domain inputs return a
generic resolver failure without IO. No preflight read.

Recheck admission in the resolver. Dispatch once with frozen ROOT. Settle
once after complete projection. Return HTTP 200 with selected data on
success. Unavailable reads yield HTTP 200, null data and RESOLVER without
details. Keep engine size and transport errors intact. Refuse reentry and
late callbacks. Keep server, principal and response storage alive through
serialization. Close all descriptors, listener and connection on every path.

## Acceptance before closure

1. Add `tests/session_directory/check.py` and a separate public Odin
   consumer. Build real noko in debug and `-o:speed`. In each mode use
   separate producer processes to create local literal runs through real
   durable dispatch. Exit producers before fresh CLI readers and a real
   loopback client and server. Use an independent expected row vector.
   Compare exact stdout, stderr, exit, HTTP status, selected JSON, error
   codes, announcement and shutdown. Verify second connection refusal.
   Check unchanged store bytes and entries after success and failure.
2. Exercise empty, latest default versus explicit JSON, table, zero,
   default ten, exact and partial pages, exhausted and missing cursors.
   Interleave newer nonmatches and repeated workflow IDs across definitions.
   Use controlled production writer clocks for equal starts with IDs 10
   and 2 in reverse insertion order. Expect 2 then 10 and latest 2.
   Cover mixed boots, terminal categories, a confirmed waiting head,
   changed original input, legacy, pinned and derived runs. Test every
   filter and cursor through both processes. Check bounded scan edges.
3. Test missing and shared roots, owner and ACL refusal, links, replacement,
   stale receipt after append, truncated journal, wrong source, pin and
   manifest, invalid tail candidate after a full page and ignored staging.
   Inject allocation and IO failure, cancellation and repeated cleanup with
   fatal bad memory and descriptor accounting. Distinguish injected cases
   from process coverage. Assert sentinel payloads never escape.
4. Exercise malformed CLI, mixed launch, wrong Host and bearer, aliases,
   variables, fragments, skip, multiple roots, mutation, store injection,
   malformed filters and overflow. Assert exact pinned errors. Instrument
   the real dispatch boundary for zero reads on denial and one on success.
   Prove no bind or stdin consumption on launch refusal. Check positive
   imports and expected private-symbol failures. Run the package skill's
   deps.py before and after. Require sessiondirectory from runhost and
   forbid reverse imports, cmd, vendor/odin-graphql and providers in the
   pure package.
5. In `odin/sessiondirectory/proofs/Verified.lean` prove for any ordered
   distinct matching list and positive page size that exclusive continuation
   after the last prefix element gives exactly the remaining suffix.
   Prove repeated pages reconstruct the list and eligible latest equals
   the head of page one. Run Lean with axiom audit and executable boundary
   examples. Reject holes and new axioms. Check native vectors separately.
   This proves list laws only.
6. Model init, admit, confirm, reject, filter, page, latest and finish
   in Quint. Require no publication after failure and exact ordered results
   on success. Record op and inputs in every post-state. Check deterministic
   witnesses for denial, stale tail, tied starts, continuation and empty
   selection plus seeded traces. Replay ITF from init through public
   production decisions. Compare every observable after each step. Require
   divergence for bypassed confirmation, limit before filter, reversed tie,
   inclusive cursor and latest ignoring workflow. Retain seed and shrink
   real failures before adding regressions. Native tests own IO and transport.

Add `verify:session-directory` in `mise.toml` and append it to test while
retaining `verify:windows` and all independent gates. Use pinned mise tools.
Fail on missing prerequisites, skips, incomplete logs or unexpected counts.
Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for private synthetic HOME, fixtures,
TMPDIR, TMP and TEMP. Separate Raven build and trace paths under `.raven`.
Clean only owned scratch. No live providers, user data, UI or external IO.
Keep processes bounded, foreground and reaped.

Verification owns `git diff --check HEAD` and
`mise run --jobs 1 verify:session-directory`. Record final exits and complete
log paths. The coordinator owns integrated `mise run test`. Merge dispatch
and aggregate additions alongside parallel lanes. No checks claimed here.
