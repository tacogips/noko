# Typed workflow execution and session rerun

First design at `062a912`. Explicit approval by independent read-only design review
is required before implementation. All 55 candidate inputs remain pending.
No verification result is claimed.

## Integration boundary

Keep all 115 operation records and modes unchanged. Restore both incoming
branches manually in the existing `workflow serve` block in `cmd/noko/main.odin`.
Insert leading `--launch` after runtime and `--rerun` or `--lineage` after control.
Preserve every original line in order, catalog precedence and the flowapi fallback.
Keep `launchWorkflow`, `workflowRerun` and `sessionLineage` on their own schemas.

Add two exclusive Darwin modes there. Use the launch tail for
`--execute-workflow N --workflow-name NAME --workflow-id ID` followed by
the existing store, once, budget, grant and file operands. Use the rerun tail
for `--rerun-session --workflow-id ID` in exactly this order.

```text
noko workflow serve --rerun-session --workflow-id ID --once --allow rerun --if-revision R --store ROOT --run-id C --from-run P --from-step S [--max-steps K] GRANT
```

K is the only new optional operand. It is a canonical positive decimal no
larger than `fr.MAX_BUDGET`. Parse exhaustively before stdin or bind. Help
exits 0 and bad arguments exit 2. Never infer a mode from a document.

The four combined runhost files already contain these hooks. Preserve them.

* `types.odin` owns the launch callbacks. `execute.odin` carries the separate
  rerun guard and brackets creation after both absence checks.
* `rerun_derive_darwin.odin` retains the nil CLI guard, existing lock requirement
  for guarded calls, checked disclosure, grant comparison and observed tuple.
* `rerun_selection_darwin.odin` releases blocker detail only for an admitted
  blocker on the pinned ordinary parent. Check identity, grant presence and
  fingerprint, seeded ancestry, source digest, final read, owner, revision and
  committed chain again. Any failure keeps the generic refusal.

Keep small schema and projection files per field in the host. It owns transport,
token, principal and reply buffers. Keep pure binding and publication decisions
in an importable Odin package independent of gql, IO and providers. Reuse
launchgate and runtimesession. Only runhost owns files, locks, execution and
confirmed reads. Expose typed evidence there. Keep private helpers private.

## Wire contract

Rust reference `a5e62e1` binds GraphQl.workflow.run and GraphQl.session.rerun
through ExecutionMutation. Mount one mutation per mode with the required
denied query sentinel. Require Operate for both and local trust for rerun.

```graphql
executeWorkflow(input: ExecuteWorkflowInput!, options: ExecuteWorkflowOptionsInput): ExecuteWorkflowPayload!
rerunSession(input: RerunSessionInput!, options: RerunSessionOptionsInput): SessionMutationPayload!

input ExecuteWorkflowInput {
  workflowName: String!
  topic: String
  runtimeVariables: JSONObject
  instanceIdentity: String
  nodePatch: JSONObject
  maxSteps: Int
  maxConcurrency: Int
  maxLoopIterations: Int
  disableDefaultLoopGuard: Boolean
  defaultTimeoutMs: Int
  botId: String
  stallRecovery: StallRecoveryInput
}
input StallRecoveryInput {
  enabled: Boolean
  checkIntervalSeconds: Int
  stallThresholdSeconds: Int
  nudgeGraceSeconds: Int
  strategy: StallStrategyInput
  nudgePrompt: String
  maxNudges: Int
  maxHandoverRestarts: Int
  handoverPromptTemplate: String
}
enum StallStrategyInput { NUDGE RERUN }
input ExecuteWorkflowOptionsInput { entryStep: String }
input RerunSessionInput {
  workflowId: String!
  sessionId: String!
  stepId: String!
  managerSessionId: String
}
input RerunSessionOptionsInput { preserveHistory: Boolean maxSteps: Int }
type ExecuteWorkflowPayload {
  workflowExecutionId: String!
  sessionId: String!
  status: String!
  exitCode: Int!
}
type SessionMutationPayload {
  result: ControlPlaneResult!
  sessionId: String
  status: String
  lineage: SessionLineage
}
type ControlPlaneResult { accepted: Boolean! status: String! diagnostics: [String!]! }
type SessionLineage {
  sessionId: String!
  parentSessionId: String
  rootSessionId: String!
  entryMode: String!
  sourceStepId: String
}
```

Use pinned gql mount, validation, coercion and selection for literals, variables,
defaults, aliases and supported fragments. Never substitute strings or rewrite
documents. Keep missing, null, false, zero and empty distinct through coercion.
Apply Rust Option defaults only afterward. Reject wrong kinds, unknown fields,
overflow and nonpositive budgets.

Pinned gql `294a7a3` mounts `JSONObject` as a schema-local scalar of kind
`.JSON_Object`. It is the Rust wire name. `WorkflowJsonObject` names the Rust
wrapper only and fails validation, as do `JSON` variables at these fields.
The engine refuses a present value that is not an object with `COERCION`.
The scalar is mounted on the `executeWorkflow` schema only.

Both fields accept an empty object. Empty and null act exactly as omission.
An object with at least one top-level member is `UNSUPPORTED`, because no
durable binding exists for it. A single null member or an empty nested patch
counts. See [execution object inputs](noko-execution-json-object.md).
Nonempty variables and patches remain an open Rust parity gap.

### Error encoding

Pinned gql emits only its fixed `Error_Code` values with fixed messages. A
resolver failure can only produce `RESOLVER`. The probe resolver only captures
coerced values. The host checks them after the probe and before any write. It
answers a refusal with a pre-reserved `gql.error_response` envelope. Do not
build a custom envelope.

| Refusal | `extensions.code` |
| --- | --- |
| Blank botId after trim, nonpositive budget | `VALIDATION` |
| Non-object value at a `JSONObject` field | `COERCION` |
| Explicit override with no exact local binding | `UNSUPPORTED` |
| Identity, tuple, revision or evidence mismatch and execution failure | `RESOLVER` |
| Defect after admission such as a failed lifecycle step | `INTERNAL` |

Parse, coercion, authorization and limit failures keep the codes chosen by gql.
The Rust codes `INVALID_EXECUTION` and `UNSUPPORTED_OVERRIDE` cannot be encoded.
This is an open parity gap.

Bind a unique local name and ID to the validated plan digest before listening.
Require an explicit trusted mapping and persist it with owner and admission.
Reject conflicting rebinding and unbound parents. Match exact bytes on reopen.
Neither a filename nor a run number establishes workflow identity. Freeze store
device and inode, grant, source, run IDs, limits and parent revision locally.
Clients can assert values only. Never consume client paths, files or credentials.

Support every option with an equivalent enforced and persisted local setting.
Match launch maxSteps and the actual entryStep. Match concurrency, loop ceiling
and guard policy only where the plan enforces the same semantics. A whole-run
deadline cannot implement defaultTimeoutMs per node. Require exact typed
bindings for nonempty variables and patches and for instances, topic, bot, stall
policy and manager. Until such bindings exist reject those forms with
`UNSUPPORTED` before writes. Empty objects need no binding.
Never discard an explicit override.

Rerun matches workflowId, source sessionId and stepId against verified evidence.
Inherit the sealed source admission. Omitted or null preserveHistory
defaults to false. False reuses source inputs and eligible messages with the
verified review overlay. True imports the verified prefix and uses the source
as family parent with its family root. False inherits the source family parent
and uses its root if parented, otherwise the new child as family root.
Reject unsupported history, inbox or override semantics before deriving.
Never equate a seeded child with verified history.

The destination budget comes only from the local `--max-steps K` operand.
Client `options.maxSteps` only asserts it. Both must be absent or both equal.
A client value without K is `UNSUPPORTED`. A different or missing value when K
is set is `RESOLVER`. Both refusals happen before writes.

Bind K through one path.

* Add `max_steps: u32` to `runhost.Derive_Request`. Zero means inherit the
  parent limit. The CLI grammar rejects an explicit zero. Existing callers
  keep zero and keep their behavior.
* `derive_request_ok` rejects values above `fr.MAX_BUDGET`.
* `derive_seal` sets `Lineage.limit` to K when nonzero and `parent.limit`
  otherwise. Require `base_used < K <= parent.limit` before any child name.
* The existing manifest, derived binding, child header and policy digest
  already carry the limit. They form the admission witness. No format changes.
* The guarded confirmation reopens the child and requires its committed limit
  to equal the sealed limit.

Raising a budget above the parent limit is not supported. This is an open gap.

## One attempt and one answer

Require `data replies ≤ confirmed terminals ≤ starts ≤ owner admissions ≤ attempts ≤ 1`
for these two roots. Each step consumes its right once.

1. Bind one authenticated loopback shot to a fresh generation, mode and tuple.
   Require the exact live principal. Check every transition from prepare,
   announcement, begin, identify and admit through commit, create, settlement,
   stop, invalidation, finish and release. Audit ignored returns in both hosts
   and runhost. Refuse illegal transitions and still drain and release owned
   resources once. Make launch_live observe stop and monotonic expiry throughout.
2. Clamp actual mount and execution with
   `limits.root_fields = min(limits.root_fields, 1)` even with wider caller
   limits. Retain tighter limits. `executeWorkflow` and `rerunSession` use
   `gql.execute_json` so aliases and fragments work. gql counts every root
   occurrence in every operation, so mixed documents, extra operations and
   repeated roots fail before dispatch. A skipped single root never calls the
   resolver. After the probe require `probe_calls == 1`. Otherwise answer
   `VALIDATION` and write nothing. `launchWorkflow` and `workflowRerun` keep
   `gql.execute_single_json` with the same clamp and keep rejecting aliases.
   Use a side-effect-free typed probe. Pre-encode every allowed selected
   outcome and failure with gql using bound IDs and lineage.
   Check escaped bytes, aliases, limits and transport framing. Reserve all reply
   storage before any durable effect, including lock creation. Copy borrowed
   values before arena release. Check allocation and length arithmetic in int
   before conversion. Free each unused response once. No fallible projection
   after mutation. Apply equivalent bounds to the existing bounded mutations.
3. Use launch_prepare and launch_execute or guarded rerun_execute once.
   Under the live owner recheck source, grant, store, unused names, revision,
   ancestry, principal, stop and deadline at the first reservation. Recheck
   cancellation between claim and publication. Runhost decides races. Never
   overwrite a cancellation with an earlier success. Before admission leave
   no writes or launches. After admission retain uncertain effects, join workers,
   report failure and never retry or remove names.
4. Require a fresh matching committed receipt, identity, definition, revision,
   chain and terminal cause. For rerun also require rerun_agrees and confirmed
   child status. Return accepted true, result status `found`, empty diagnostics
   and session status `completed`, `failed` or `cancelled` per rerun_owned.
   Both session IDs identify the child. Recovery lineage uses `rerun`, the
   immediate source, its verified recovery root or source ID when absent,
   and the selected step. Unknown ancestry cannot establish absence.
   Reject waiting, running, unknown, damaged or conflicting evidence.
   A directory, published flag or CLI exit proves no terminal outcome.

## Allocation failure before dispatch

The engine request arena can absorb a failed bookkeeping allocation and still
answer with data. Both typed hosts reserve replies through a latch that records
any out of memory result. A recorded failure answers `INTERNAL` and never
enters the launch or derive owner. The host tests fail each allocation in turn.
The latch does not reclaim memory that the arena itself may lose on that path.

## Launch projection

This checkout enables the following `executeWorkflow` answer. It applies after
the fresh committed receipt, identity, definition, revision and chain in step 4
match. `workflowExecutionId` and `sessionId` are both the canonical decimal run
id N of the confirmed run.

| Confirmed terminal cause | Answer |
| --- | --- |
| `Succeeded` | `status` is `completed` and `exitCode` is 0 |
| `Cancelled` | `status` is `cancelled` and `exitCode` is 130 |
| `Timeout` or any other terminal cause | `RESOLVER` error with no data |
| Missing, pending, unknown or damaged | `RESOLVER` error with no data |

The outcome is unknown before execution, so error rows cannot be refused before
mutation. Their durable records remain. Never retry them. The two exit codes
follow the local `exit_for_report` mapping of a committed cause. They are not
read from a process exit.

The supplied Rust sources omit `launch/linked.rs`, which builds the payload.
Rust tests show completed and cancelled statuses and an execution error for a
node timeout. They do not show numerical exit codes or equality of the two IDs.
The IDs and codes above are local rules. Rust parity for them stays an open gap.

## Implementation status and integration notes

No gate result is claimed here. `verify:graphql-operations` owns it.

* `odin/typedrun` holds the pure decisions and the identity record. Runhost
  writes `h-N/identity` and the root records `w-n-HASH` and `w-i-HASH`.
* `--launch` and `launchWorkflow` write no identity. A typed rerun therefore
  refuses their runs and plain CLI runs as unbound parents.
* `preserveHistory` true and `managerSessionId` are `UNSUPPORTED`. The existing
  derive creates a seeded child and does not import verified history.
* The typed hosts keep cooperative signals. The `--launch` mode keeps its
  earlier signal handling and `launch_live` now observes the stop flag.

`tests/graphql_operations/check.py` replays the Quint model from init through
the public `typedrun` decisions and runs targeted mutants on them. Phase and
counters in that replay are runner bookkeeping. It certifies no production IO
and no principal check. Host tests cover those. The same script checks a public
consumer and the private helpers of `typedrun`. The host tests sweep allocation
failures for `executeWorkflow` and `rerunSession`.

These acceptance items below are not yet covered. They stay open.

* Real cancelled and timeout launches, claim races and exact expiry boundaries.
* Damage to any durable witness other than the run identity record.
* Public consumer and private symbol probes for the new runhost names.
* A real failed child.

## Acceptance and handoff

* Start with real nondefault launch maxSteps and matching entryStep, then a
  locally trusted rerun with explicit preserveHistory false and matching
  `--max-steps` and `options.maxSteps`. Vary names, IDs and steps. Compare
  selected and full responses with independent reopened admissions, receipts,
  outputs and two-generation lineage. Check unchanged parent and verified
  prefix import or explicit refusal. Reproduce owner cancellation, frozen patch,
  instance drift and damaged witness cases.
* Cover rerun budgets with K absent, one-sided values, a different value and
  both bounds. Cover launch completed with 0, cancelled with 130 and a local
  deadline timeout answered as `RESOLVER` with a durable failed record. Assert
  both IDs. Cover every error code row. Cover aliased, fragment, skipped and
  repeated roots through both gql entry points.
* Drive production debug and `-o:speed` binaries over real loopback. Exercise
  all three incoming modes and ordinary CLI fallback. Test bad token, actual nil
  principal without helper substitution, foreign and retired rights, wrong scope,
  stop after bind, exact expiry, near-denial transitions, duplicate execution,
  mixed aliases and fragments, stale revision, cardinality, budget and byte
  boundaries, failed reply allocation and teardown. Compare trees and fixture
  calls on refusal. Inject claim races and readback damage, restore fixture
  bytes and reopen. Check leaks and independent public and private import probes.
* Run warning-free Lean proofs over the production tuple equalities, strict
  lifetime and inclusive size bounds, one-use admission and terminal projection.
  Prove mismatch implies refusal and publication implies matching evidence.
  Exercise boundary vectors. Model actual phases, rights, inputs, effects and
  refusals in Quint. Replay deterministic witnesses from init through public
  production decisions and compare every observable. Kill mutants dropping
  trust, stop, revision, reservation or terminal checks and swapping family
  and recovery roots. Retain minimized regressions. Proofs do not certify IO.
* Use pinned mise tools and existing Odin flags. Fail closed on missing inputs.
  Resolve the build root before changing HOME. Isolate scratch per AGENTS.md.
  Keep binaries, traces and synthetic fixture HOME, XDG, databases and stores
  in separate private Raven run paths. Use only joined local fixtures. No live
  providers, secrets, user data, GUI or external services. Clean only owned paths.
* Preserve Sonnet 5.6, Hako SQLite without Turso, Miko `7d9eb47`, gql `294a7a3`,
  all consumers, proofs, tasks and dependency order. Add only
  `verify:graphql-operations` once to the test aggregate. Verification owns
  diff, vet, combination and preview checks and the serial operations,
  rerun-blocker, graphql-rerun, graphql-launch, rerun-evidence and graphql-runtime
  gates. The coordinator runs `mise run test`. Record final exits and complete
  log paths. Missing evidence leaves the gate open.
