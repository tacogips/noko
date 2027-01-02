# Public GraphQL session mutations

First design against candidate `8560d038`. Implementation waits for explicit
Neon approval. Preserve [control](noko-graphql-control.md), [session views](noko-graphql-session-views.md)
and [rerun](noko-graphql-rerun.md), including their independent gates.

## Public contract

At `a5e62e1a` see `crates/core/noko-surface/src/catalog_rows.rs` for
`session.stop`, `session.continue` and `session.resume`. Under
`crates/services/noko-graphql/src`, use `schema.rs` for the locally trusted
Operate check, `execution.rs` for the types and `registry/input.rs` for the
object scalar. Mount the following fields with pinned odin-graphql types.

```graphql
scalar JSONObject
type Mutation {
  stopSession(input: StopSessionInput!): SessionMutationPayload!
  continueSession(input: ContinueSessionInput!): ControlPlaneResult!
  resumeSession(input: ResumeSessionInput!, options: ResumeSessionOptionsInput): SessionMutationPayload!
}
input StopSessionInput {
  workflowId: String!
  sessionId: String!
  reason: String
  managerSessionId: String
}
input ContinueSessionInput {
  workflowId: String!
  sessionId: String!
  input: JSONObject!
}
input ResumeSessionInput {
  workflowId: String!
  sessionId: String!
  managerSessionId: String
}
input ResumeSessionOptionsInput {
  acknowledgeInterruptedExecutions: [String!]
}
type ControlPlaneResult {
  accepted: Boolean!
  status: String!
  diagnostics: [String!]!
}
type SessionMutationPayload {
  result: ControlPlaneResult!
  sessionId: String
  status: String
  lineage: SessionLineage
}
type SessionLineage {
  sessionId: String!
  parentSessionId: String
  rootSessionId: String!
  entryMode: String!
  sourceStepId: String
}
```

## Binding and admission

Extend only the existing Darwin `workflow serve --control` branch. After
`--control ID --store ROOT --once --allow` accept these additional exact tails.

```text
stopSession --if-revision R --workflow-id W
resumeSession --if-revision R --workflow-id W [GRANT]
continueSession --if-revision R --workflow-id W [GRANT]
continueSession --if-revision R --workflow-id W --question-id Q GRANT
```

Reuse typed workflow ID validation, `runhost.control_request`, canonical
positive run ID, private absolute root, revision bounds, full question key
and existing grant grammar. Reject bad tails before stdin or bind with exit 2.
Keep cancel, continue and resume with their existing workflow fields, scalar
replies and arguments. Never grant both spellings together. Preserve all
other modes and catalog precedence.

Use the control one-shot loopback host, deadlines, exact Host and bearer,
fresh principal identity and generation, and spend the attempt before
framing. Freeze the full launch tuple. A bearer conveys no launch grant.
Mount only the allowed root with a denied query placeholder. Use
`execute_single_json` with control limits and a side-effect-free probe.
Require one operation, one expanded and included root, no alias, one probe
and a complete valid projection. Reject hidden siblings, merged roots,
duplicate keys, invalid variables, defaults, fragments, directives, arguments
and nested selections before any store call. Compare both IDs byte for byte
with local operands. Use `.JSON_Object` for JSONObject. Never parse query text
by hand or let client data supply paths, revision, grant or question authority.

Omitted and null optional values are absent. Reject any supplied non-null
reason or manager ID, even empty, and any nonempty acknowledgement list with
`UNSUPPORTED_OVERRIDE`. Empty options and empty lists are defaults. Without Q
require the empty continuation object and dispatch as resume. With Q require
exactly one Boolean member `answer` and pass its actual value to Continue.
Reject other shapes with `CONTINUATION_UNSUPPORTED` before reading. Never
discard input or substitute a default answer.

Reserve bounded owned success and error storage before reading. Validate
the entire selected response shape using typed probe values and retain a
bounded projection for filling selected fields only, including nulls, lists
and escaped strings. Check worst-case sizes and arithmetic against control
limits. Never re-execute a mutation to serialize it. Copy retained values
before arena teardown. The caller frees the response with its allocator.
Release unused buffers, read handles and owned projections on every exit.

## Checked decision

Keep generation, reservation, admission and settlement in `odin/controlsession`.
Put the typed request decision and result mapping in `odin/sessionmutations`
without IO, transport, Darwin or provider imports. Expose one synchronous
execute operation over a borrowed authority and typed owner callbacks for
both control and a future web host. Neither consumer needs to import main
or parse CLI output. Compose schema, native callbacks and transport in the
allowed Darwin host files. Keep handles private to their owners.

For each generation let D count guarded writes dispatched, A owner admissions,
C confirmed write settlements, T confirmed terminal observations used instead
of dispatch and S accepted replies. Require
`0 ≤ C ≤ A ≤ D ≤ 1`, `D + T ≤ 1` and `S ≤ C + T`.
Only completed resume or empty continue may accept through T. A live matching
principal, scope, valid input, reserved output and exact bound revision are
necessary for either path. Retirement is permanent and suppresses late
success. No delivery failure restores an attempt.

1. After admission to the read phase use `runhost.identity_bound` and
   `session_read` to establish the sealed workflow, run, binding, receipt
   and R. Reject missing, foreign, unstable or unconfirmed evidence. Verify
   derived lineage with `lineage_project` and `recovery_root`. Recheck identity
   and receipt around observations. Never infer workflow ownership from W.
2. Answer confirmed terminal heads read-only as below. For other heads use
   `runhost.control_execute` with Cancel, Resume or Continue and the existing
   `Control_Guard`. Recheck live authority and the pinned identity at owner
   admission. Require exclusive existing ownership, exact receipt and R,
   matching question and grant where applicable. No busy marker, repair,
   lock creation or second coordinator. A refusal before admission changes
   nothing. A parked resume may confirm R unchanged.
3. Require one admission and Confirmed. The returned terminal bit alone
   cannot identify the outcome. Read back the same binding and identity at
   exactly the returned revision, check terminal agreement and verify lineage
   before settlement. Fail closed on races, overflow, inconsistent evidence
   or expiry. An error after admission can leave durable work. Never retry
   automatically or claim rollback.

## Replies and differences

Follow Rust `execution/launch.rs`, `launch/orphan.rs`, `recovery.rs`,
`continuation.rs` and `terminal.rs`. Continue returns the result directly.
Stop and resume include the verified session ID, session status and lineage.
Use the same ID in lineage, verified parent or null, verified root, entry
mode `resume` for these local controls and null for an unavailable current
step. Never invent a source from the last execution or rerun origin.

| Confirmed case | accepted | result status | Session status or diagnostic |
| --- | --- | --- | --- |
| Stop with verified cancellation | true | found | cancelled |
| Resume or continue settled | true | found | succeeded maps to completed, workflow failure to failed, cancellation to cancelled, nonterminal to running |
| Completed resume or empty continue | true | completed | completed, unchanged |
| Cancelled resume or empty continue | false | cancelled | cancelled, explain that the session cannot resume and suggest rerun from a step |
| Answer to completed or cancelled head | false | completed or cancelled | Explain that the session is already finished and input was not delivered |

Use empty diagnostics on acceptance and one safe diagnostic on typed refusal.
Only a confirmed workflow outcome can report failed with acceptance. Reject
unknown or infrastructure outcomes. Stop on a terminal head returns
`SESSION_NOT_RUNNING`. Failed heads cannot be recovered here. Preserve
GraphQL errors with null data and safe `extensions.code` for provider
rejections. Use `scope_insufficient` for insufficient local authority,
`SESSION_NOT_RUNNING` for absent or mismatched stop targets,
`EXECUTION_READ_FAILED` for stop read failure, `EXECUTION_FAILED` for
unconfirmed stop and `SESSION_CONTROL_UNAVAILABLE` for other stale,
unavailable or unconfirmed controls. Preserve transport authentication
and engine validation failures. Never expose store details.

Rust could signal live runs and follow rerun destinations, recover interrupted
branches with validated acknowledgements and append arbitrary object messages
to supported routes with deduplication and `CONTINUATION_PENDING` on conflict.
The local owner supports exclusive cancellation, existing guarded recovery
and one pending Boolean question. Refuse busy owners, unsupported recovery,
unbound legacy runs and arbitrary messages. No simulated delivery, imported
session recovery or independent message ledger. Local body limits are tighter
than Rust's 1 MiB continuation limit. Keep these parity gaps visible.

## Implementation notes

The shared entry is `sessionmutations.execute` in `odin/sessionmutations`. The
terminal observation T is `cs_observe_terminal` in `odin/controlsession` and
only the resume scope may use it. The control host is
`odin/cmd/noko/session_mutations_darwin.odin`.

The causes failed, step limit, timeout, stalled and exhausted are workflow
failures. Ambiguous, internal and out of memory are never reported as success.
The cancelled session diagnostic names `noko workflow rerun`, which is the
local command, where Rust named `noko session rerun` with a step placeholder.

## Acceptance plan

* Prove the inequalities and necessary acceptance conditions by induction
  over the typed transition relation in Lean, including refusal, retirement,
  replay and invalid evidence. No admits, new axioms or assumed conclusion.
  The theorem covers decisions. Native checks establish transport and storage
  facts. Model the same observables independently in Quint. Record init,
  operation and all inputs. Require deterministic witnesses for every verb,
  both answers, terminal replay, stale head, wrong grant, duplicate dispatch,
  expiry and failed confirmation. Replay decoded inputs through the production
  Odin decision from an external consumer and compare all outputs after init
  and each step. Require a changed expected acceptance on a stale trace to
  fail at that step while the original passes.
* Pin Rust integration cases from `execution_continuation.rs`,
  `execution_launch/callfree_resume.rs`, `recovery_fence.rs` and server
  `phase6_domains_http/execution_routes.rs` and `inline_builtin/cancellation_test.rs`.
  Exercise the actual CLI over authenticated ephemeral loopback with literals,
  variables, fragments, status-only and full nested selections. Vary IDs,
  workflow, revisions and lineage. Assert exact envelopes, types, diagnostics,
  missing fields and codes. Count zero reads and writes for every invalid
  request, bad authority, unsupported option and reservation failure.
* Use private synthetic typed runs on pinned Hako SQLite. Reopen independently
  after stop, resume, empty continue and each Boolean answer. Compare receipts,
  revision, terminal cause, lineage, pending key and actual branch effects.
  Replay with a fresh host at old and current revisions. Prove no duplicate
  consumption or launch. Compare unchanged heads and absence of markers on
  refusals including busy, missing, stale, wrong question, grant or workflow
  and damaged receipt. Inject post-admission failure and readback drift.
  Verify no success even after disconnect or retirement. Exercise legacy
  workflow verbs and the shared entry from a separate consumer.
* Add `verify:graphql-session-mutations` to the normal mise test aggregate
  with proof, model, replay, failure control, dependency guards and native
  checked and optimized runs with bad memory fatal. Keep all existing tests,
  counts, mutants and tasks. Use isolated build roots per AGENTS and keep
  generated traces and binaries under `.raven`. Retain minimized regressions
  under `tests/graphql_session_mutations`. No live provider or external service.
  The verification node owns the scope checks and this gate alongside
  `verify:graphql-control` and `verify:graphql-session-views`. Require complete
  logs and exit statuses. The coordinator owns full integration. Neon reviews
  hardcoding, readability, product behavior, proof and test integrity and
  reports remaining gaps separately before final acceptance.
