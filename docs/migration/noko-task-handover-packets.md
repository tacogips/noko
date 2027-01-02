# Local task handover packets

First design. Keep implementation blocked until explicit approval by independent
read-only design review. No acceptance evidence yet.

## Scope and authority

At Rust revision `a5e62e1aa6e2420f1a24de437dcba95ebf516340`, catalog_rows
separates task.handover, task.handover-query and task.awaiting-handover.
The workstore request belongs to a running task attempt. The disk provider
injects the actor and returns a request before a packet exists. Preserve that
split. Signed assignment history remains solely in workboard. Never infer a
task attempt from assignment, review delivery, session status or a result file.
Leave all work commands, signatures, grants and board bytes alone.

Support Darwin and one explicit task boundary. Use an existing persistent
`noko workflow run --store ROOT --run-id R GRANT FILE` with a strict Plan_1
serial Boolean question. Require the normal complete launch grant. Use the
literal seed, serial fanout and pass join shape in
`odin/runhost/question_pin_test.odin` with the question on item zero.
Require a committed seed completion and Park before any agent dispatch.
Accept only declaration `publish` with prompt `Publish result?` or
`screen` with prompt `Confirm screen access?`. The former requires input.
The latter denotes local presence with required trait `screen`. Neither
performs the named action. Refuse every other shape, backend extension,
unbound session, legacy wait, derived run, profile, monitor and window.

Add these product forms in the same executable. S is
`--store ROOT --topic TOPIC`. W is the explicit operator write tail
`--profile local --target local --operation noko.task.LEAF --write --expected V`
for exactly the named leaf. V guards the task generation, zero for first bind.

```text
noko task bind S T --run-id R --question-id Q --if-revision N W
noko task handover S T --reason manual W
noko task seal S T --request-id X W
noko task handovers S T [--handover-id H]
noko task awaiting S [--trait NAME]...
noko task serve S --profile request --task T --generation G --allow handover --once
noko task serve S --profile packet --task T --once
noko task serve S --profile awaiting --once
```

Bind is the opt-in producer entry. It verifies the actual pending occurrence
under exclusive run ownership. It opens a running local task attempt at that
controlled pause. Running describes the task lifecycle only. No child is
claimed, started or stopped. Handover records deferred intent. Seal is the
explicit host checkpoint command. It reopens the same pause, consumes X and
publishes a waiting task and immutable packet together. It grants no resume
right. Only existing workflow continue with Q, N and fresh matching GRANT
can answer. Existing resume, cancel, deadlines and recovery retain precedence.

Use a private absolute root, canonical `topic:SLUG`, positive canonical u64
run IDs and separate task IDs matching `t-[a-z0-9]{1,32}`. Q is the existing
224 lowercase hex park token and N its revision. Match both against replay.
Scope by pinned root identity, topic and task. One run may bind once across
the root. One current generation per task. Allow a successor only after
confirmed terminal closure of the prior run with a fresh run and next
generation. Retain old packets and supersede the old generation atomically.
Never retarget pending intent. Refuse overflow and ID reuse.

## Checked transitions and storage

* New pure `odin/taskhandover` owns bounded values, request and seal
  decisions, canonical encoding and selection. No host, SQL, GraphQL,
  workboard or driver imports. New runhost files own production operations
  and private SQLite access using the pinned Hako archive as in eventstore.
  Keep owner handles, issuer and writes private. Expose no seed, raw insert,
  caller-supplied evidence or unchecked commit API. A small `odin/taskapi`
  adapts the authenticated mount. Compose in the CLI host. Share decisions
  and projections with CLI. Borrow inputs for the synchronous call only.
  Copy validated results into caller allocator storage before closing.
  Provide release, zero failed results, wipe scratch and unwind statements,
  transactions, descriptors, replay workspaces and plan handles in reverse order.
* Runstate alone defines reservation, Park, Answer and terminal transitions.
  Runstore alone owns selected journal publication. Runhost
  `session_read_observed` and `session_stream_matches` check the receipt
  against identity, revision, chain and terminal. A matching summary alone
  cannot establish a question. Reopen frozen source through strict admission,
  verify binding, header, policy, source revision and instance pin. Use
  `committed_replay` with the real result reader and confirmed checkpoint.
  Check selected head equality again. Correlate observed records and prefix
  digests with this same replay. Discard observations on any failure.
  Recheck pinned names, bytes and root at publication. No receipt repair,
  recovery append, grant inference or external file reread.
* For writes take the existing root owner via runstore.acquire before
  SQLite BEGIN IMMEDIATE. Revalidate the live token, lock binding and
  expected head under that lock through commit. Add a narrow checked
  owner guard in runstore if needed. Never persist a process token.
  Fence the durable attempt by root, topic, T, generation, R, binding,
  exact Park key including ticket and attempt, N and receipt chain.
  Require the sole current reserved key unchanged, pending Q, valid boot
  and time budget, no stop or terminal and the exact bound head at request
  and seal. A replacement on the same ticket still fails. Reacquiring
  the lock in a fresh process must reprove all durable facts.
* Only bind creates the private versioned database. Pin its identity and
  schema. Use local rollback journal, full sync, foreign keys, bounded
  prepared statements and checked affected counts. Keep a root enrollment
  marker outside SQLite binding root, database identity and schema so
  disappearance after initialization fails closed.
  Publish it durably before acknowledging first bind. Refuse incomplete
  initialization except explicit bind recovery of a validated matching
  first commit. Reject links, unsafe permissions, replacement and unknown
  versions. No Turso. The database owns only task generations, immutable
  source references, requests and seals. Never mirror mutable run state.
* Enforce unique attempt, request per attempt, packet per request and
  scoped foreign keys. Check consecutive generation history, row revision,
  expected predecessor and reciprocal links. Bound, requested and sealed
  have revisions 1, 2 and 3. Host issues X and H as distinct prefixed
  128-bit random lowercase hex IDs. Use host UTC milliseconds with fixed
  three-digit Z timestamps. Reject regression and require a successor
  packet to outrank its predecessor. Validate input before deduplication.
  Pending retries return the original X and time unchanged. A consumed
  request conflicts on new admission. Exact seal retry returns the same
  validated H without rewriting. A stale request stays inert.
* Commit only task rows. On definite failure roll back. On ambiguous
  commit or lost reply reopen and resolve by the fenced unique key.
  Never report success from provisional bytes. Busy or uncertain ownership
  yields conflict. No automatic effect retry. Reads use existing-only
  read-only snapshots without lock creation, migration, journal repair
  or side files. Recheck all selected run heads after collection before
  releasing the snapshot. Fail on drift. A pristine store is empty.
  Missing expected evidence, orphan links or corrupt rows fail the entire
  authorized result. Ignore uncommitted candidates. Do not fall back.

## Authenticated surface

Use the work-detail Oneshot transport and runtimesession lifecycle with
fresh synthetic stdin bearer in tests, exact Host, ephemeral IPv4 loopback,
one attempt, existing expiry, wipe and release. Freeze one root, topic,
operation and host-issued principal. Bind single-task profiles to T and
request to G. Require the literal allow tail for that mutation only.
Reject missing, repeated, mixed or reordered grants before stdin or bind.
The bearer never confers workflow launch or continuation authority.
No HTTP input can supply identity, grants, root, clocks, state or dispatch.
Use pinned odin-graphql single-operation validation before resolver effects.
Reject aliases, repeated roots, conflicting fragments, extra inputs,
wrong kind, introspection and budget overflow before store access.
Check topic visibility at issuance and each row. Omit inaccessible rows
before joins. Never look up a foreign topic by bare ID.

```graphql
input RequestTaskHandoverInput {
  taskId: String!
  reason: String!
  immediate: Boolean
  target: String
  sinks: [String!]
}
mutation { requestTaskHandover(input: {taskId:"t-a", reason:"manual"}) {
  taskId taskState decisionKind requestId errors { code message }
} }
query { taskHandover(taskId:"t-a") {
  handover { handoverId taskId digest reasonKind resumeStepId brief packet }
  errors { code message }
} }
query { tasksAwaitingHandover(traits:["screen"]) {
  tasks { taskId handoverId reasonKind requiredTraits needsAnswer questionText createdAt }
  errors { code message }
} }
```

Require non-null input and taskId. Optional `handoverId: String` and
`traits: [String!]` default to absent as does explicit null. Optional
request nulls use defaults. Support only manual, deferred, no target,
empty sinks or store alone. Reject blank or other reasons, immediate,
file, command, gitRef, partner delivery, principal and unsupported CLI
flags. No remote cancellation, takeover, heartbeat, report or answer API.
Success returns T, `running`, null decisionKind, X and empty errors.
Return nullable handover and non-null lists. Unknown visible lookup gives
null without error. A visible H belonging to another task gives not_found.
Failure clears nullable success fields and lists one fixed code and safe
message. Use invalid_input for unsupported values, unauthorized for
scope denial, not_found for absent request target, conflict for stale
state and internal for integrity or IO failure. Failed lists return no
rows. Preserve transport auth errors. CLI emits equivalent JSON with
exit 0 on success, 2 for usage and 1 for operational failure.

## Packet and query invariant

Build version 1 from verified rows and replay only. Include id, taskId,
fromAttemptId (Q), fromSessionId (decimal R), generation, createdAt,
requestId, workflow with revision, instance and park chain, contract with
empty guardPolicy and actual resumeStepId, reason, brief, sinks and digest.
Use `userInputRequired` with question id Q and approved text or
`userPresenceRequired` with presence traits from the closed declaration
mapping. Use fixed brief text per kind. Omit all other source text, paths,
answers, credentials, outputs and artifacts before sizing or hashing.
Expose packet as a JSON object leaf. If needed use a checked response
adapter for that selected leaf after engine validation. Never splice raw
stored JSON. Derive every sibling from the same verified envelope.

Require compact UTF-8 JSON, recursively byte-sorted keys, preserved array
order, minimal JSON escapes and canonical unsigned decimals. Hash with
SHA-256 after setting digest to empty string and sinks to an empty array.
Require empty stored sinks and equal lowercase hex embedded, column and
recomputed digests. Rebuild and compare exact canonical bytes against
source even for a valid hash. Reject duplicate decoded keys, unknown
fields, bad types, invalid UTF-8 and trailing bytes. Limit packets to
8 KiB, brief and question to 128 bytes each, traits and sinks to 8 entries
of 1 to 32 lowercase ASCII letters, visible tasks to 64 and generations
per task to 16. Enforce capacity at bind. Preserve stricter transport
limits and fail oversized responses whole.

Exact reads verify the named sealed history including terminal predecessors.
Latest takes maximum (createdAt, id) in byte order. Awaiting selects that
winner per task before filtering. Require sealed, current generation and
nonterminal task. Exclude succeeded, failed, cancelled and superseded.
Never revive an older match. Sort survivors ascending by the same pair.
Absent traits impose no filter. Supplied traits must contain every required
trait. Empty matches only empty requirements. Question text is null for
presence. needsAnswer is true only for an input question without a
confirmed matching Answer_True or Answer_False. Verify the packet Park
prefix through the current receipt and follow runstate ticket lineage.
An answer on another occurrence never counts. Missing required history
is an error. A submitted answer or an unconfirmed tail proves nothing.

## Implementation and acceptance order

1. Land pure decisions and independent canonical vectors. Prove in runnable
   Lean that successful new seal implies pending unique intent, equality
   of every scoped fence and confirmed live Park, and that applying it
   twice adds exactly one packet. Exhibit success and stale rejection.
   Require a dropped attempt check to break the proof. No admits or new
   axioms. This covers decision logic only.
2. Land runhost validation, SQLite and CLI producer. Test unbound and busy
   runs, stale generation, wrong attempt, changed owner, replaced lock,
   missing seed result, substituted source or pin, stale receipt, cancelled
   pause, duplicate request and competing clients. Cut before and after
   each commit and before replies. Reopen and count effects. Require no
   extra dispatch, cancellation or journal change. Inject allocation,
   sync and SQL faults and check rollback, leaks and release.
3. Land reads and authenticated mounts. In both debug and `-o:speed`
   use fresh real binaries for workflow run, bind, GraphQL request, CLI
   seal and CLI reads. Reverse with CLI request, seal and both GraphQL
   reads. Compare exact bytes and fields to independent expected data.
   Race CLI and HTTP requests. Use scripted offline workers only for
   authorized continue. Check both Boolean answers at the confirmed
   post-answer barrier before terminal settlement. Check foreign and
   uncommitted answers. Repeat after completion and new generation.
   Exercise multiple tasks, equal times, exact older H, latest, trait
   subsets, empty list, invisible tasks, same T across topics and wrong
   H. Check absent store directory contents, deleted expected rows,
   unsealed newer candidates, malformed and rehashed substituted packets,
   each size boundary, redaction markers, bad bearer, grant substitution,
   alias and variable attacks with zero unauthorized calls.
4. Add seeded Rust Quint and deterministic ITF witnesses for bind, request,
   contention, owner loss, drift, seal, retry, reopen, answer and selection.
   Record init, operation and all inputs. Replay decoded inputs only through
   public production decisions from a separate consumer. Compare every
   state, fence, error, ordered ID, answer flag and effect count each step.
   Require divergence for skipped scope, receipt, attempt or grant,
   double consume, reversed tie and unconfirmed answer mutants. Restore
   and rerun baseline. Retain minimized reproductions under tests.
   Check external imports, private access failures and transitive deps.py
   boundaries. Keep SQL and transport out of replay.
5. Own `tests/task_handover_packets` and `verify:task-handover-packets`.
   Wire all components and the aggregate in mise.toml. Append the six
   `noko.task.*` leaves in operator discovery with exact help, grants,
   examples and bidirectional reachability checks. Reconcile ordinals
   at integration without renumbering existing entries. Preserve other
   gates, proofs, gitlinks, roles and pins. Keep incomplete checks failing
   with exact outstanding cases and preserve working increments.

Use pinned mise tools only. Resolve `root=$(python3 -B scripts/odin_paths.py)`
before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for synthetic
HOME, TMPDIR, TMP, TEMP and fixtures. Separate builds, traces and complete
logs under checkout .raven. Clean only owned scratch. No user files,
real secrets, live providers, public listener, UI or external services.
Own and reap all test children. Fail closed on missing prerequisites,
witnesses or logs. Verification records exit status and complete log path
for each foreground command. The coordinator owns integrated `mise run test`.

```sh
git diff --check HEAD
mise run --jobs 1 verify:task-handover-packets ::: verify:graphql-work-detail
```
