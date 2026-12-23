# Answer a sealed task question

First design against `87cbcbec`. Implementation waits for independent Neon
approval. Neon owns any revision and a separate Neon review must approve it.
No verification evidence yet.

## Public contract

At `a5e62e1a` under `crates/services/noko-graphql`, follow
`src/inventory.rs` (TaskHandover, Operate), `src/handover.rs`,
`src/registry/input.rs` and `src/handover/disk.rs`. Register this mutation
with pinned odin-graphql. Preserve ordinary selection subsets, inline input,
whole input variables and individual scalar variables.

```graphql
scalar JSONObject
input AnswerTaskInput {
  taskId: String!
  questionId: String!
  answer: JSONObject!
  principal: String
}
type TaskHandoverGraphQLError { code: String! message: String! }
type TaskHandoverMutationPayload {
  taskId: String
  taskState: String
  decisionKind: String
  requestId: String
  errors: [TaskHandoverGraphQLError!]!
}
extend type Mutation {
  answerTask(input: AnswerTaskInput!): TaskHandoverMutationPayload!
}
```

Use `.JSON_Object`. The scalar accepts objects including the empty object.
The question determines which objects can be delivered. Omitted or null
principal uses the authenticated actor. Check any supplied string for exact
equality before domain validation. Never derive authority from input.
There is no client request ID, revision, handover ID or grant argument.

Return the verified task ID, `scheduled`, `answer`, null requestId and
empty errors only for confirmed delivery. Keep the packet request ID private
to this operation. On domain failure clear all four nullable fields and
return one error using existing `task_code_name` messages. Use
`unauthorized` for absent actor, spoof or scope denial, `invalid_input`
for invalid identifiers or answer schema, `not_found` for no visible sealed
packet in the authorized scope, `conflict` for stale, busy or consumed
state and `internal` for integrity, IO or uncertain delivery. Keep transport
and GraphQL validation failures at their existing layers.

## Issue one local capability

Extend only the Darwin packet route in `task_serve_main`. Proposed ordered form

```text
noko task serve --store ROOT --topic TOPIC --profile answer --task T --generation G --principal A --run-id R --question-id Q --if-revision N --allow answer --once GRANT
```

The trusted launcher supplies the actor and complete workflow continuation
grant. Reuse task scope, actor, positive canonical counter and
`runhost.control_request(.Continue, ...)` checks. Reject malformed, repeated,
mixed or missing operands before stdin, bind or store access. Pin the exact
task, generation, run, full Park token and revision for the launch. Reuse
Oneshot and runtimesession with fresh stdin bearer, ephemeral IPv4 loopback,
exact Host, one attempt, deadlines, stop and release. Require the live
mount principal pointer and generation. No other profile gains this root.

Use `execute_single_json` with a side effect free probe. Check duplicate
decoded keys before conversion, operation kind, single unaliased root,
arguments, coercion, selections, response capacity and live authorization
before dispatch. Reject ambiguous or merged roots, skipped operations,
unknown fields and budget overflow. Compare T and Q with the grant.
For the current publish question accept exactly one member `answer` of
Boolean type inside the object. Preserve false. Refuse extra keys, empty
objects, strings, numbers and nulls. Reserve selected success and failure
output before IO. Malformed or denied requests must make zero store calls,
including lookups. Count the first read separately from continuation.

## Invariant and delivery

For each scoped Park occurrence, at most one Answer can commit across all
channels. Success implies one authorized admission and a confirmed Answer
of the submitted value on the original reserved key. A refusal before
admission changes no journal, task row or worker state.

1. Use `runhost.task_lookup` with the latest selector over existing Hako
   SQLite. Require the verified current sealed packet for ROOT, TOPIC, T,
   G, R and Q, nonterminal, still needing input and without a successor.
   Exclude presence. Pin the packet ID, request, digest, instance and Park
   chain. Never substitute an older packet or a newer pending question.
2. Pass the decoded Boolean to `runhost.control_execute` with a Continue
   `Control_Guard` at N and the normal native control platform. The owner
   must verify the existing exclusive lock, exact receipt, replay, pending
   key including attempt, revision and full grant. In the single pre-effect
   admit callback repeat the read-only packet check under that owner,
   compare all pinned facts and recheck lifetime. Refuse drift or inability
   to revalidate. Never acquire a second writer or infer permission from
   a prior read.
3. Let production `answer_one` consume the reservation and deliver input.
   Require one admission, Confirmed outcome, live settlement and reopened
   evidence. Match the verified packet and confirmed `session_events` Park
   at N with its subsequent Answer by serial, attempt and Boolean. Require
   the reopened head revision to equal the revision returned by control.
   Fail closed on missing or inconsistent evidence.
   No direct journal edits, SQLite answer mirror, repair or automatic retry.
4. Rust `crates/core/noko-work/src/workstore/handover.rs` requires waiting
   state and advances its version once. Both identical and opposite retries
   after consumption conflict, even after lost reply or restart. Neither
   resumes work. A fresh grant can succeed only while the original Park is
   still confirmed pending. Never claim rollback after an uncertain effect.

Keep pure typed admission and settlement in `odin/taskhandover` free of
vendor and IO imports. Expose a reusable typed registration in
`odin/answergraphql` with caller-owned stable schema storage, root, input,
shared output definitions and typed host callback. Register shared types
once. Keep runhost, SQLite, transport lifecycle and platform composition
in the CLI host. Borrow request values only during execution, copy retained
fields into bounded storage, reject overflow, release responses with their
allocator and wipe scratch on every exit.

## Acceptance

* Pin the spoof query from `tests/integration/handover_boundary.rs` with
  zero calls and payload unauthorized. Pin the inline errors-only selection
  from noko-server integration tests `builtin_host/callee_takeover.rs` and
  `phase6_domains_http/inline_builtin/catalog_handover_test.rs`. Verify
  empty object coercion independently from local schema refusal. Exercise
  full payloads, null and matching principal, variable types, aliases,
  duplicate members, wrong roots, expired and foreign grants, bad bearer,
  allocation failure and every rejected answer shape with call counters.
* In fresh processes run a real synthetic workflow to Park, bind, request,
  seal and read its packet. Issue the answer profile and POST over actual
  loopback for both values. Reopen and independently decode journal,
  receipt, packet, worker input and joined result using the checks from
  `tests/answer_cross` and `tests/task_handover_packets`. Require one
  matching Answer, no second reservation and one offline worker delivery
  on clean completion. Cut after confirmed answer before dispatch, check
  needsAnswer clears, retry both values, then recover by normal resume.
  Race CLI continue and HTTP. Check stale revision, generation, replaced
  attempt, owner contention, cancellation, presence, corrupt packet,
  unconfirmed tail and topic isolation. Compare effect counts and bytes.
* Prove in Lean that admission implies every scope and live Park fence,
  consumption disables both retries and success requires matching confirmed
  evidence. Exhibit both successes and stale refusal without proof holes
  or new axioms. This covers the decision model only. Run seeded Rust Quint
  and deterministic ITF witnesses for each transition including owner
  loss, crash, reopen and conflicts. Replay init and decoded inputs through
  production Odin decisions from an external package. Compare all state,
  outcome, value and effect counts each step. Require a compiled revision
  check mutant to diverge on its stale witness and baseline to pass.
* Under `tests/graphql_answer_task` check external registration beside
  another root, dependency boundaries with deps.py and native checked and
  speed builds with bad memory fatal. Wire `verify:graphql-answer-task`
  into the normal mise test aggregate. Preserve existing tests, counts,
  proofs, mutants, package guards and all unrelated modes. Use pinned tools,
  isolated synthetic fixtures per AGENTS.md and .raven for generated output.
  Verification owns diff and scope checks and the answer, work-control
  and work-detail gates. Record final exits and complete log paths.
  The coordinator owns the full suite.

## Remaining differences for Neon review

Rust accepted `{}` for the historical approval question and scheduled
takeover with decision, evidence and reservation rows. Current local packets
issue only Boolean input or presence. There is no lossless empty-object
answer for that Boolean. Continue can already finish the workflow before
reply. `scheduled` describes the accepted transition only. No general
schema validator, durable Rust actor decision, takeover reservation or
general server mount is claimed. Keep these gaps explicit in review.
Check product behavior, hardcoding, readability and proof and test integrity
independently. Leave unsupported parity open.
