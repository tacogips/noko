# Historical execution object inputs

First design against `227bcc6a` and the combined operation sources.
Implementation requires explicit approval from independent read-only design
review. No checks have run for this amendment.

## Historical contract

At Rust `a5e62e1`, `registry/input.rs` names the scalar `JSONObject`.
`WorkflowJsonObject` is its Rust wrapper only. Both fields in `execution.rs`
are optional. In `execution/launch/inbound.rs` absent variables become `{}`.
In `execution/launch_overrides.rs` an empty patch visits no nodes and leaves
the patch map empty. Other controls still contribute independently.
The historical test `node_patch_applies_to_dispatched_payload` changes the
start model. Accepting that request unchanged would lose data.

## Boundary and invariant

Use the coordinator's approved odin-graphql `294a7a3`. In
`odin/cmd/noko/execute_serve_darwin.odin` mount exactly one schema-local
`gql.Type_Def{name = "JSONObject", kind = .JSON_Object}`. Use nullable
`gql.ty("JSONObject")` for both `ExecuteWorkflowInput.runtimeVariables` and
`nodePatch`. Keep all other schemas unchanged. Use gql planning, wrapper
compatibility, defaults and opaque coercion without aliases for the type,
document rewriting or a second decoder.

After coercion, measure each field independently in the private probe.
Omission and explicit null contribute no override. A present non-null value
must be an object. Its contribution is unbound iff its top-level member
count exceeds zero. Even one null member or an empty nested patch counts.
No durable binding exists for either nonempty map. Never filter members,
apply part of a patch or fall back to an ordinary launch.

Keep the comparison in import-free `odin/typedrun`. Feed measured shape and
count facts into its public execute decision. Combine bad shapes with
`bad_object` and nonempty maps with `unbound` by logical OR. Preserve prior
facts. For fixed other inputs, replacing either absent field with null or
`{}` must leave the decision, launch intent, effective inputs, payload and
durable admission unchanged. Neither field can grant authority.

Keep schema storage stable through last use. Borrow body and principal
through execution and gql values only during each callback. Retain scalar
facts only. Release request arenas on every exit. Transfer one selected
response and free each remaining buffer once with its original allocator.
Check lengths in `int` before conversion to `size_t`. Allocation failure
before dispatch must leave zero effects.

## Refusal and publication

Keep the first gql failure and its typed envelope. Test isolated failures
by exact `extensions.code` with no success payload.

| Condition | Code |
| --- | --- |
| Malformed wire JSON or duplicate decoded keys | `BAD_REQUEST` |
| Unknown wrapper name, incompatible variable declaration or duplicate literal keys | `VALIDATION` |
| Non-object leaf, missing or null required variable, invalid object default | `COERCION` |
| Blank bot, nonpositive budget or defensive bad shape after coercion | `VALIDATION` |
| Valid nonempty object without a binding | `UNSUPPORTED` |
| Bound identity or asserted value mismatch | `RESOLVER` |

Keep host validation before unsupported forms before mismatches. Preserve
authentication, authorization, limits and lifecycle errors. Retain the
inline number and whole-input patch array negatives. Expect `COERCION` at
the new scalar boundary. Test defensive `VALIDATION` independently.

Keep the single `workflow serve` hook, exact live principal, Operate grant
and extra local trust for rerun. Clamp roots to the tighter of one and the
caller limit. Require exactly one resolver call per successful reply probe.
Probes have no execution effects. Reject extra occurrences even if merged,
aliased, skipped or reached through fragments. Refuse a skipped sole root.
Reserve all replies before owner entry. Every preflight denial has zero
dispatches, locks created, store changes and fixture starts.

Only runhost owns reservation, execution and committed evidence. Keep
`data replies ≤ confirmed terminals ≤ starts ≤ admissions ≤ attempts ≤ 1`.
Recheck liveness, grant, identity, digest, revision and ancestry under the
existing guards. Keep uncertain records after admission. Never retry.
Preserve the existing terminal projections and guarded `rerunSession`
budget and lineage comparisons. Rerun inherits sealed inputs and gains no
object fields. History import, manager overrides, unbound controls and full
Rust error and exit-code parity remain open gaps.

## Acceptance after approval

Extend `tests/graphql_operations/check.py` with this authenticated HTTP
request on the real one-shot CLI loopback service in debug and `-o:speed`.

```graphql
mutation Run($v: JSONObject!, $p: JSONObject) {
  run: executeWorkflow(input: {
    workflowName: "demo", runtimeVariables: $v, nodePatch: $p, maxSteps: 5
  }, options: {entryStep: "start"}) {
    workflowExecutionId sessionId status exitCode
  }
}
```

1. Send `{"v":{},"p":{}}`. Repeat with each field alone, inline objects,
   a whole `$input: ExecuteWorkflowInput!` variable, omitted optional
   variables, nullable nulls and empty defaults. Check explicit null
   suppresses a nonempty optional default and omission activates it.
   Compare matched fresh fixtures against omission. Inspect actual fixture
   inputs, unchanged authored payload, reopened identity, limits, receipt
   and outputs. Vary names and IDs to catch hardcoded answers. Require one
   completed run with both IDs and exit 0. Rerun that parent with matching
   step, revision, grant, false history and matching budget. Reopen child
   and parent and verify recovery lineage and unchanged parent bytes.
2. Replace the old empty refusal with `{"primary":true}`. Try
   `{"start":{"model":"patched"}}`, unknown nodes, frozen changes,
   `{"start":{}}` and `{"k":null}`. Pair each nonempty field with an
   empty peer. Check unrelated unsupported controls still refuse.
   Exercise strings containing JSON, numbers, booleans, lists, wrong case,
   `JSON`, `WorkflowJsonObject`, typed input and list declarations,
   malformed nested values and invalid defaults even when overridden.
3. Exercise real duplicate roots on both typed routes, mixed operations,
   aliases, fragments, skipped selections and valid single aliases.
   Keep bad token, nil or retired principal, wrong grant, stale revision,
   stop, expiry, budget and identity negatives. Compare complete store
   trees and fixture counts. Count owner calls at production dispatch.
   Damage fixture identity, require refusal, restore exact bytes and
   reopen successfully. Sweep allocator failures and check leaks on
   success, refusal and teardown. Verify help exits 0 and bad args exit 2
   before stdin or bind.
4. Use an independent Odin importer for the public decisions. Check private
   helpers stay inaccessible and inspect compiler dependencies for no gql,
   transport, storage or provider imports in typedrun. Keep host tests on
   production mount and dispatch. Preserve all earlier open acceptance work.

## Proof and replay

Extend the owner proofs with a runnable warning-fatal Lean 4.36.0 theorem
over both measured fields and arbitrary existing facts. Prove equality
with the original decision for every default pair. Prove either positive
member count excludes admission, with validation taking precedence.
Check zero, one and maximum representable counts. Assume successful gql
coercion and faithful measurement. The theorem does not verify parsing,
memory or IO. Keep existing proofs intact and use no proof escapes.

Model init, authentication, planning, probe, refusal, reservation, owner
entry, confirmation and release in Quint. Record mode, operation, inputs,
rights, root counts, field states, prior facts, evidence, refusal, starts,
writes and replies. Check denial safety and the one-attempt bound.
Require deterministic success and refusal witnesses for both fields and
rerun. Replay seeded ITF from init through public production decisions
using decoded inputs only. Compare every observation after each step.
Reject mutants that accept one member, reject zero, clear prior refusal,
ignore duplicate roots or publish without evidence. Require clean replay
after restoration. Keep minimized genuine failures under tests.

## Integration handoff

After approval update `noko-execute-and-rerun-compatibility.md` to retire
the `081c612` workaround and revise the schema, error rows and pin.
Keep `--execute-workflow`, `--rerun-session`, `--launch`, `--rerun` and
`--lineage` distinct. Preserve `launchWorkflow`, `workflowRerun`, control,
ordinary fallback, operator tables, ODIN flags, Sonnet 5.6, read-only
profile history, Miko and Hako SQLite without Turso. Leave vendor files,
gitlinks and `mise.toml` untouched. Extend the existing gate in place.
`verify:graphql-operations` is the sole amendment task and must appear
once in the release aggregate. Retain all three incoming tasks.

Use pinned mise tools only. Resolve the AGENTS build root before changing
HOME. Use a private run for TMPDIR, TMP and TEMP. Separate private Raven
builds, traces and fixtures including HOME, XDG, stores and databases.
Use synthetic workflows, ephemeral test tokens and joined local fixtures
only. No live providers, real credentials, user data, GUI or external
services. Clean only owned paths.

Verification owns diff, CLI vet, combination, pin and preview checks and
the serial `verify:graphql-operations`, `verify:rerun-blocker`,
`verify:graphql-rerun`, `verify:graphql-launch`, `verify:rerun-evidence`
and `verify:graphql-runtime` jobs. The coordinator owns `mise run test`.
Require final exit status and complete log path per check. Missing tools,
incomplete logs or untested candidates leave acceptance open.
