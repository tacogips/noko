# D55 · Parent and descendant progress

Design only for `family_progress_owned` (`noko gql session-progress`).
Source baseline `0884d4ac0d083542235a8722742f3fc5f8c91e9b`, from
`parent-and-descendant-visibility.json`. Keep Q1 in `parity-cli.md` open.
The question is whether a local supervisor can identify the same confirmed
parent, inspect each descendant's progress, recognize omitted work and
recover the same view after reopening. Require independent expected facts
even where two consumers agree.

## What changed

At Rust `a5e62e1aa6e2420f1a24de437dcba95ebf516340`,
`src/commands/services/graphql/session.rs` (run, view, ScopedLoader)
read a local snapshot, optionally adding children and truncated. The
schema in the adjacent `schema.rs` chose locally trusted Admin. Under
`crates/services/noko-graphql/src/session_views.rs` that permits all
owners in that store. Only restricted scopes reload by owner and omit
foreign branches. Do not demand same-database tenant filtering of D55.
`crates/core/noko-observe/src/rollup.rs` visited stored children by
creation time then ID, skipping repeats before charging 1,000 including
root, without a separate depth cap. The integration assertion in
`tests/integration/cli_graphql.rs:315–331` proves only the intended command
success, with no descendant oracle.

Switching gql/ graphql prefixes or consuming one compact JSON line instead
of JSONL is a presentation comparison. Preserve exact grammar and streams
including JSONL refusal. Loss of the CLI child switch, ordinary activity
refusal, receipt-only native progress, decimal IDs, changed error channel
(Rust kept GraphQL errors on stdout), explicit grants, authenticated
transport, order, bounds and unavailable fields change observable behavior.
Configured history and a successful monitored report cannot establish
family visibility. Test the existing public replacement for separately
confirmed runs in one private root. No ambient access, new reader, schema,
policy, product change or ledger closure.

## Smallest independent lane

Extend only `tests/graphql_public_sessions/cli.py` in the existing
`sessions(work, binary)` path for every supplied binary. Add local helpers
with these contracts (`Object = dict[str, object]`, validated JSON objects,
`World` and `Server` as already imported).

```python
def receipts(world: World, runs: Path, ids: tuple[str, ...]) -> dict[str, int]: ...
def views(server: Server, revisions: dict[str, int]) -> dict[str, Object]: ...
def descendant_progress(world: World, runs: Path, grant: list[str | Path],
                        started_ms: int, ended_ms: int) -> None: ...
```

Bracket build_runs with UTC milliseconds. Call the comparison after the
original clean server stops and before corruption. Keep reads, exact list
membership, all filters, refusal, damage, cycle and recovery assertions.
Use separate stores for additions. No second runner, imports from gates
that execute on load, validation edits or replacement mocks. Use explicit
check failures, never a skip. Compare decoded types strictly (bool is
not an integer), reject duplicate keys, extra data and partial errors.

Use the existing private work directory, World allowlisted environment,
0700 directories, 0600 data and synthetic executable only. The launch
grant returned by build_runs belongs exclusively to fixture writers.
Use World.run with bounded waits. No inherited HOME, credentials, external
dial, desktop, real provider or fallback. Each Server context owns its
foreground child, reads fresh ephemeral authentication from its private
record after IPv4 loopback readiness, stops with clean exit and empty
remaining streams and reaps even on failure. Never reuse endpoint state
as authority. Keep credentials in memory only outside that host record.
If absent or malformed, fail closed without probing other homes or hosts.

After setup snapshot both stores and launch records by relative entry,
type, mode and bytes without following links. Check unchanged after each
read group including denials and restart. Separate deliberate fixture edits
from reads and compare again after restoration. Allow only normal host
record lifecycle outside stores. No extra provider starts, repair or writes.
Keep decoded copies local to the case. Report case, safe field and failure
class only, never tokens, absolute fixture paths, prompts or raw responses.
Release disposable fixtures after all children exit, including on failure.

## One family, three distinct observations

Use existing A from workflow run 7 and reruns 10 from 7 and 11 from 10
at step a. Never reconstruct this family separately for the other reader.

1. For each N in 7, 10, 11 require `noko session progress N --store A`
   exit 0, empty stderr and exactly the compact LF-terminated receipt in
   `runhost/session_recovery_darwin.odin:native_receipt` order, numeric
   u64 revision, sessionId string N, terminal true. Retain revisions by ID.
2. For both prefixes run `noko gql session-progress N --store A` and its
   long form. Default, explicit json and text require exit 1, empty stdout,
   exact `SESSION_STORE_ERROR UNMONITORED\n`. Missing 99 in sound A gives
   `SESSION_NOT_FOUND\n` instead. Append `--include-children` to valid
   operands including monitored 9. Also try missing store operand pair,
   09 and `--output jsonl` separately. Require 2, empty stdout and exactly
   `INVALID_SESSION_ID\nusage: noko graphql|gql session-progress N --store ROOT [--output json|text]\n`.
   Parser refusal precedes dispatch. Preserve the dedicated one-run
   Progress grant in activity_cli_darwin.odin.
3. Start `noko serve --port 0 --graphql-public --graphql-runs A` only.
   Issue separate authenticated POSTs for `{ workflowSession(sessionId: "7") }`
   and `{ sessionProgress(sessionId: "7", includeChildren: true) }`,
   repeating for each N and with false and omitted on progress. Require
   HTTP 200, only the requested data field and no errors. These are JSON
   values without selection sets. Default and false must match exactly
   with the ordered 18 KEYS and no rollup fields.

Pin snapshot and digest IDs, parents null/"7"/"10", snapshot root "7",
workflow "parent", status completed, no current step or failure. Require
canonical decimal revision strings equal to the numeric receipt and
snapshot metadata revision. Check unmonitored metadata, derived lineage,
executions start/draft/a then a alone for each rerun. Digest terminal
"succeeded", engine and age null, execution counts 3/1/1, positive budget
as in metadata (null if absent/zero), gateVisitCounts {}, previousStatus,
currentStage, activeBackend, createdAt and updatedAt null. True adds only
children and truncated to that digest. Require exactly 7 → 10 → 11,
10 → 11 and leaf 11 with [], once per ID per traversal. Every nested
object has only digest, children and truncatedChildren. Compare each whole
digest to its own standalone read. Every cut flag is false. Return all
stable observations keyed by case. Stop, reap, reopen unchanged A with
fresh authentication and repeat the matrix including receipts. Reject the
old bearer and require identical stable values.

Keep 9 separate. Require both activity aliases to succeed with empty stderr,
one-line JSON and full dotted text per `tests/session_activity/check.py`
alias_reports. Compare ID, revision, succeeded terminal and engine counters
to reopened evidence and public progress for 9. Activity status succeeded
maps to public completed. Preserve activity's null compatibility fields.
For each sample bracket the call and require integer age in
[max(0, before − ended_ms − 5), after − started_ms + 5] ms. Compare
stable fields across restart without freezing elapsed time.

## Denial and recovery controls

* Build B with distinct workflow marker, own 7 and derived 77. Prove
  7 → 77 under B alone. A stays identical with no B markers and direct
  77 snapshot and progress return SESSION_NOT_FOUND. Exercise the actual
  tree POST without bearer and with wrong bearer (401 invalid_bearer),
  foreign Origin with valid bearer (403 invalid_origin), then authenticated
  public profile without runs grant (GraphQL errors). Use base.refused
  for transport. For GraphQL refusals require errors and absent/null data,
  no partial digest, children or private values. Recheck authorized success.
* Replace one unrelated paired candidate half in a private A copy with a
  symlink into B. Require entire tree refusal even though 7 is intact.
  Restore original and compare full tree. This tests root isolation.
  Valid same-UID copies do not simulate a foreign owner.
* At existing corrupt child receipt failure also compare the restored
  tree with baseline on the same server and after restart. Keep missing
  ancestor and both cyclic member refusals in lineage_cycle, listed cycle
  members and disconnected clean 7 with empty children and no cut. Save
  clean pairs before damage and restore in the disposable case to verify
  exact recovery. Never infer that a missing edge must be invented.
* Separately reproduce `tests/graphql_session_snapshot/check.py:175–187`
  workflow run-child 8 with max-steps 6, avoiding failed 8 in A. Require
  base snapshot (null parent, root and ID "8", completed), preserve base
  activity refusals on unmonitored evidence and require true to fail
  without children. Add this pair to a sound ordinary family store without
  ID collision. Base ordinary reads survive, list and ordinary rollup fail
  closed until removal. Verify restored tree. Embedded work has no
  followable child ID. Keep inline visibility open independently.

## Bounds and ownership

In `odin/cmd/noko/web_sessions_darwin.odin`, sessionProgress takes
sessionId String! and includeChildren Boolean! default false. After field
admission and `session_public_read(root: string, id: u64, a: mem.Allocator)
-> Public_Session`, the true path takes even its root digest from
`runhost.session_public_tree(root: string, id: u64, limit: int, a: mem.Allocator)
-> Public_Tree`. Monitored activity must match ID and revision.
The launch root is borrowed for the host lifetime. The caller releases the
preliminary owner with public_session_release and the tree by pointer with
public_tree_release on every path. Confirmed sessions move once into
sessions[i] aligned with entries[i], clearing sources. The tree owns both
slices and nested allocations through its allocator. No retained borrowed
views or second frees. Project into the request arena before release.

The reader checks private local ownership, paired directory IDs, binding,
receipt, source, journal and derived manifest, rescans the set and rechecks
root device/inode. A bad candidate fails the scan. Compare quiescent stores
only. Stable membership does not prove atomic revisions across writers.

* Add a second direct sibling in a separate copy after 10, with lower
  numeric ID (e.g. 6) and distinct later start on the same boot. Verify
  startMs precondition and preorder 7,10,11,6, preserving nested shape.
  Native comparison sorts by boot bytes, start_ms then numeric ID.
* Use real adjacent reruns for a separate chain, transplanting intact
  confirmed pairs from side stores as in lineage_cycle if necessary.
  At 64 edges require 65 IDs, direct last ancestry success and no cuts.
  Add edge 65. Require the same prefix, only depth 64 marked
  truncatedChildren, empty children there and global truncated true.
  Direct snapshot and progress at depth 65 must refuse. Reopen and
  repeat, remove the extra pair and verify recovery. Record any writer,
  response size or serialization depth obstruction at its actual layer.
  A blocked wire case remains open.
* In a separate root with 256 confirmed independent literal runs require
  singleton tree success. Add a 257th valid pair and require scan refusal,
  then restore. Keep the separate 4,096-entry ceiling and list limit 64.
  Neither capacity refusal nor list paging demonstrates node truncation.
* Keep lower-layer evidence separate. No public limit argument exists.
  For the incoming small-limit probe a separately scoped runhost test must
  call the typed reader on confirmed 7/10/11 at 2 and 3. Expect .Confirmed,
  (id, above, depth) = (7,-1,0),(10,0,1) with only 10 cut and global true,
  then also (11,1,2) with no cuts. Check aligned session IDs and release
  each owner. For 1,000 and 1,001 total distinct nodes use only pure wide
  inputs to `publicsessions.rollup(nodes: []Child, root: u64, limit: int,
  out: []Entry) -> (Rollup, bool)`, limit 1,000, caller-owned sortable
  nodes and sufficient output. Expect 1,000 visits in both, only the latter
  cuts root and sets global truncation. Repeats consume no slots. Preserve
  existing zero, cycle, order and depth tests. These additional vectors
  remain outstanding outside the Python lane. Never lower a production
  cap or credit supplied projections as real HTTP results.

## Acceptance and disposition

The coordinator owns execution. Require the existing
`verify:graphql-public-sessions` foreground path with each selected binary,
including release mode at release, and evidence that each new case ran.
Retain dependency checks, counted fatal-memory native tests, Lean controls,
Quint witnesses, invariant, seeded production replay and both mutants.
Keep public dispatch, web host, directory, snapshot, views, activity,
session commands, package, safety and check-mode checks and final aggregate.
Record checked commit, mode, case outcomes, final exit and complete log
path for each gate. No verdict for missing, partial or timed-out evidence.
No new transition system or exact algorithm is introduced. No additional
formal obligation arises from observing existing readers. Any future new
state machine needs a reviewed Quint invariant and production replay,
any new exact algorithm a reviewed Lean theorem and controls before code.

A dropped grandchild, swapped siblings, wrong revision, leaked foreign
marker, false cut, partial success on denial, extra launch or changed
reopened result must fail even if both aliases agree. Preserve a minimized
synthetic reproducer and isolate writer, confirmation, traversal, projection
or transport before proposing any fix. Such a supported-outcome failure
is an implementation gap. The current source shows missing comparison
coverage. No execution verdict or need for an additional shipped reader
is established. Any such reader needs separate evidence and authority.
