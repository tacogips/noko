# Manager communications on GraphQL

First design for the prepared 87cbcbec candidate. Acceptance is open.
Only Neon revises this design. A separate independent Neon reviewer must
approve it before implementation. Preserve [manager messages](noko-manager-messages.md),
[runtime authority](graphql-runtime.md) and [snapshot limits](noko-graphql-session-snapshot.md).

## Source check

At a5e62e1a under `crates/services/noko-graphql`, `src/schema/profile_schema.rs`
merges the manager roots. `src/profiles.rs` requires Read for the query
and Operate for mutations. Use `src/manager.rs` for types and values and
`src/commands/services/graphql/manager.rs` at repository root for all four
variable documents. The client requires message text or a file. The
resolver also accepts a send without text. It accepts absent, null or empty arrays for
actions and attachments and rejects every other value.

The Rust SQLite `crates/core/noko-store-sqlite/src/manager_control.rs`
checks a claim only when supplied, generates a separate receipt per unkeyed
publication and copies the original message on requeue. Its tests cover
owner isolation and reopen. The service test `tests/integration/manager_control.rs`
expects five publications and counts resume calls even on receipt hits.

In `odin/cmd/noko`, `manager_serve_darwin.odin` freezes one run and grant
and requires a launch revision for writes. `manager_server_darwin.odin`
already returns null for an omitted or null manager ID. It exposes paged
typed messages, lacks the JSON snapshot and cannot look up another run.
All three mutations require manager, key and wire revision. Send requires
text and lacks both JSON inputs. The send intent and list fields already
exist. `manager_darwin.odin` returns local delivery status on requeues.
`managerjournal.execute` delivers only to SQLite. None resumes a workflow.

## Separate schema, shared owner

Keep the existing CLI, typed schema, grants, pagination, attachmentRevision
and terminal rules intact. A JSON leaf and a selectable list cannot share
the same field in one schema. Add an explicit trailing `--legacy` to
`workflow serve --manager ID --store ROOT --once --allow ACTION [--if-revision R]`
for the compatibility schema. Retain the launch fence for every write.
Allow literal `lookup` instead of ID only for legacy read with an explicit
owner-wide manager read grant. A numeric launch stays run-bound.
Never select authority by inspecting a document.

Expose typed root and type definitions, grant checks and request execution
from `odin/managergraphql` for a caller composing general `/graphql`.
Allow all four definitions together and a grant-filtered mount. Keep
registration storage stable for the mount lifetime. Pass a typed synchronous
owner callback and request-local context from the Darwin host. Import
pinned odin-graphql and pure managerpolicy there in the adapter. Keep CLI,
transport, Darwin, providers and SQLite out of that package. Share the
existing one-shot transport and manager_perform path. No integrated server.
Borrow inputs through the call, copy retained values before arena or
statement release and free owned results once with the caller allocator.

## Wire contract

Use the exact lower camel case roots below. Each mutation takes only
`input` of its corresponding capitalized root name plus `Input!` and
returns the corresponding `Payload!`. All inputs share required String
fields workflowId and workflowExecutionId and nullable String fields
managerSessionId and idempotencyKey. No wire ifRevision. All output
strings and lists including their elements are required unless marked.

* `managerSession` takes nullable String managerSessionId and returns nullable
  ManagerSessionView with session and messages both JSON! leaves.
  Absence, null or an invisible claim returns null. Return an object and
  the complete ordered array, never encoded strings or the first page.
* `sendManagerMessage` adds nullable String message and managerNodeExecId
  and nullable JSON actions and attachments. Return accepted Boolean true,
  managerMessageId, createdCommunicationIds containing that ID,
  workflowId, workflowExecutionId and the supplied managerSessionId or
  the historical empty string. Return empty parsedIntent and queuedNodeIds
  lists and null rejectionReason. ManagerIntentSummary has kind and
  nullable targetId and reason. queuedNodeIds contains strings.
* Both requeues add required String communicationId and nullable String
  reason. `replayCommunication` returns sourceCommunicationId,
  workflowExecutionId, replayedCommunicationId and status.
  `retryCommunicationDelivery` returns communicationId for the source,
  activeDeliveryAttemptId for the child and status. Return historical
  `queued` only for confirmed acceptance into the durable local inbox.

Preserve missing or null as one absent value and distinguish each empty
array from null in stored payload and intent. Accept a null message as
an explicit payload with no text. Never substitute empty text. Retain
existing validation for supplied text, keys, IDs, digest, node and reason.
Reject unsupported JSON before opening storage. No file or URL access.

## Invariant for every request prefix

A new publication extends exactly one authenticated execution by one
unique ordered ID at its confirmed revision. Prior receipts and payloads
remain immutable. No refusal changes claims, counters, deliveries or run
state. A confirmed delivery failure follows a committed publication.

1. Reuse one-shot identity, live generation, reservation, deadline and
   settlement. Require matching principal, owner, original root, operation,
   grant and target at authorization and dispatch. Preserve one raw root,
   whole-document validation, budgets, widest receipt probe, one owner
   call and effect-free projection. Reserve errors before mutation.
   Invalid input or denied scope reaches no writer. A lost projection
   cannot repeat or undo a commit.
2. Only managerjournal opens the private Hako SQLite ledger. For lookup
   obtain a candidate run from the pinned owner namespace by exact claim.
   Treat it as a hint. Under runhost.manager_borrow recheck root identity,
   owner, bidirectional claim, binding, head and prefix links before
   reading in one SQLite snapshot. Never scan arbitrary runs or widen a
   numeric grant. Damage or changed evidence is unavailable. A miss
   creates nothing. Bound the full result and fail on overflow.
3. For writes freeze expected revision in trusted host context before
   dispatch. Compare it to durable evidence under the run lock and
   BEGIN IMMEDIATE for every fresh publication. No blind adoption of
   a newer head. Keep managerpolicy.admit, due and settle authoritative.
   Reject terminal GraphQL writes, outstanding fresh work, invalid nodes
   and mismatched claims. Only a valid first named send establishes a
   public claim. An omitted manager targets the authorized execution
   without claiming a public name. Preserve its history when later named.
   Use a private execution identity disjoint from public names and keep
   the same order and receipt namespace across that change. A supplied
   requeue manager must already match.
4. Scope keys by owner, immutable execution and operation. Use disjoint
   generated receipt identities for absent keys. Each such call is fresh.
   Version length-framed intent including optional presence, source,
   reason, node and payload. Preserve old NMR1 records and their revision
   comparison. For legacy hits compare the original wire intent and
   verify the stored admission prefix. A changed intent conflicts.
   A hit returns the original ID without allocating order or spending
   another failure. Only pending work at the same live head may finish.
5. Commit receipt, claim if needed, payload, links, positive signed
   64-bit order and pending publication together. Check exhaustion and
   affected counts. Replay only delivered sources in that execution.
   Retry consumes one open failure atomically. Copy the source payload,
   keep the immediate source and reason separately. Commit inbox and
   delivery together in the second transaction. Confirmed refusal returns
   CONTINUATION_FAILED with the durable ID even on repeat. A failed child
   can itself be retried. Pending, uncertain or corrupt evidence cannot
   yield success. Reopen to resolve ambiguity or return unavailable.
   Preserve existing error codes, rollback, handle cleanup and redaction.

## Differences to report

Rust serialized the entire owned SessionSnapshot and manager WorkflowMessage
rows. Manager_Evidence supplies IDs, digest, revision, terminal flag and
committed keys. It lacks full executions, variables, timestamps, step
routing and detailed status. Return a documented local session projection
with sessionId, workflowId, revision and terminal plus the same messages
as the outer array. Include communicationId, createdOrder, original
payload and actual delivery status on each row. Mark unavailable historical
fields explicitly in an unavailableFields list on each affected object.
Never infer a step from an ordinal or label failed work delivered.
If stored payload presence cannot be recovered, fail the affected read.
Preserve typed readers of old rows. Refuse an unrepresentable null body
on the old non-null projection without fabricating text.

Local IDs, bounds, launch fencing, one-shot grants, manager-only sources,
separate inbox and refusal of review, window and active dispatched work
differ from Rust. No monitor queue, message-file CLI expansion, external
delivery, answer or resume authority. Rust calls resume_session even on
duplicates. Local queued means inbox acceptance only. Keep continuation
separately authorized. Unkeyed requests cannot safely repeat after reply
loss. Report these gaps separately from schema compatibility and keep
full parity open wherever evidence or authority is missing.

## Acceptance after approval

* Add `verify:graphql-manager` to normal mise test alongside unchanged
  `verify:manager-control`. Preserve package guards, models, mutants,
  assertions and counts. Check transitive imports and exercise registration
  from a separate consumer with an unrelated root. Use pinned tools,
  private synthetic parked runs under the prescribed isolated build root,
  checked and optimized native builds with bad memory fatal. No Turso,
  live providers or external traffic.
* Drive real workflow manager CLI including both retry spellings and
  authenticated loopback HTTP with the four Rust documents verbatim,
  inline variants, aliases, fragments, defaults, nulls, omissions and
  empty arrays. Derive IDs and revisions from durable results. Cover two
  owners and runs, lookup versus numeric grants, unclaimed then named
  history, keyless repeats, changed presence, old ledger reopen and
  full JSON beyond two rows. Compare exact selected data and errors.
* Alternate fresh processes and modes for send, duplicate, replay twice
  with one key, refused send, refused retry twice with one key and
  successful retry of that child. Require five ordered publications,
  three inbox rows, exact IDs, bodies, links, receipts, spent failures
  and unchanged run evidence after reopen. Use existing driver faults
  around both commits, race claim and retry writers and lose a reply.
  Verify pending recovery once and no stale dispatch after head advance.
* Assert HTTP 401, scope denial, wrong owner, workflow, claim, source,
  stale revision, terminal, conflict, overflow, corruption, unsupported
  actions and attachments, invalid variables, duplicate or skipped roots,
  bad selections and over-budget responses. Check exits, call counts,
  redaction and complete before and reopened state including absent stores.
* Prove by induction in Lean that fresh authorized steps preserve prior
  key mappings and extend order once within bounds, hits and denials
  preserve publication history and a failure has at most one retry child.
  No admits or new axioms. This covers the pure transition only.
  Record init and every input in deterministic Quint witnesses for both
  race orders, optional identity, stale, duplicate and failure recovery.
  Replay decoded inputs through production Odin decisions and compare
  all observables and state after every step. Require a mutant allowing
  a spent retry to diverge on that step. Missing traces or crashes fail.
  Keep generated artifacts under .raven and minimized regressions under tests.
* Verification owns the supplied commands, final exit statuses and complete
  log paths. The coordinator owns full integration. Independent Neon review
  checks hardcoding, readability, product behavior, proof and test integrity
  and lists residual gaps separately. No incomplete gate counts as passing.
