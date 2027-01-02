# Workflow catalog and execution summary

First design on `87cbcbec`. Independent Neon approval is pending. Only Neon revises this design. No implementation or verification has run.

## Historical wire contract

Check against `a5e62e1a` under `crates/services/noko-graphql`, especially `src/inventory.rs`, `src/registry/{input,output,provider}.rs`, `src/execution{,/read}.rs` and `testdata/contracts/graphql-full-serve-machine.sdl` at repository root. The real host also applies `crates/core/noko-registry/src/gqlprovider/{mod,provider,policy}.rs`. Schema fixture acceptance alone does not establish host permission.

~~~graphql
type Query {
  workflows(filter: WorkflowFilter): WorkflowListPayload!
  workflow(target: WorkflowTargetInput!): WorkflowQueryPayload!
  workflowExecution(workflowExecutionId: String!): WorkflowExecutionSummary
}
type Mutation {
  registerMutableWorkflow(input: RegisterMutableWorkflowInput!): WorkflowMutationPayload!
  updateMutableWorkflow(input: UpdateMutableWorkflowInput!): WorkflowMutationPayload!
  deleteMutableWorkflow(input: DeleteMutableWorkflowInput!): WorkflowMutationPayload!
}
input WorkflowFilter {
  query: String
  description: String
  scope: WorkflowRegistryScope
  sourceKind: WorkflowSourceKind
  provenance: WorkflowProvenance
  mutable: Boolean
  activationState: WorkflowActivationState
}
input WorkflowTargetInput { workflowId: String!, scope: WorkflowRegistryScope, originId: String }
input WorkflowBundleReferenceInput { kind: WorkflowBundleReferenceKind!, value: String! }
input RegisterMutableWorkflowInput {
  definition: JSONObject
  bundle: WorkflowBundleReferenceInput
  overwrite: Boolean
  activationState: WorkflowActivationState
}
input UpdateMutableWorkflowInput {
  target: WorkflowTargetInput!
  definition: JSONObject
  bundle: WorkflowBundleReferenceInput
  expectedDefinitionRevision: String
}
input DeleteMutableWorkflowInput { target: WorkflowTargetInput!, expectedDefinitionRevision: String }
type WorkflowListPayload { workflows: [WorkflowRegistryEntry!]!, errors: [WorkflowRegistryError!]! }
type WorkflowQueryPayload { workflow: WorkflowRegistryEntry, errors: [WorkflowRegistryError!]! }
type WorkflowMutationPayload {
  accepted: Boolean!
  overwritten: Boolean!
  workflow: WorkflowRegistryEntry
  retiredWorkflows: [WorkflowRegistryEntry!]!
  errors: [WorkflowRegistryError!]!
}
type WorkflowRegistryEntry {
  originId: String!
  workflowId: String!
  name: String!
  description: String
  scope: WorkflowRegistryScope!
  sourceKind: WorkflowSourceKind!
  provenance: WorkflowProvenance!
  mutable: Boolean!
  activationState: WorkflowActivationState!
  valid: Boolean!
  packageName: String
  packageVersion: String
  definition: JSONObject
  definitionRevision: String
  diagnostics: [WorkflowRegistryDiagnostic!]!
}
type WorkflowRegistryDiagnostic { severity: String!, path: String, message: String! }
type WorkflowRegistryError { code: WorkflowRegistryErrorCode!, message: String!, workflowId: String, originId: String }
type WorkflowExecutionSummary { session: WorkflowExecutionSessionSummary!, nodeExecutions: [WorkflowExecutionNodeSummary!]! }
type WorkflowExecutionSessionSummary {
  sessionId: String!
  workflowName: String!
  workflowId: String!
  transitions: [WorkflowExecutionTransitionSummary!]!
}
type WorkflowExecutionTransitionSummary { when: String }
type WorkflowExecutionNodeSummary { nodeExecId: String! }
~~~

* List live user workflows including deactivated heads. Omitted or null filters impose no test. Only USER, WORKFLOW, MUTABLE and true are eligible when supplied. AUTO, PROJECT, PACKAGE, IMMUTABLE or false give INVALID_FILTER. Match ACTIVE or DEACTIVATED exactly. Lowercase both sides for substring search. Query matches name, ID or safe description. Intersect with description search on the same redacted display text. Preserve catalog order across pages in one consistent read. Return all matches or a bounded error. List definition and revision are null. Detail includes inactive entries. Scope defaults to AUTO at decoding, but web detail, update and delete require explicit USER and nonblank exact origin. Missing qualifiers give INVALID_WORKFLOW. Reject foreign origins with INVALID_ORIGIN and absent exact targets with WORKFLOW_NOT_FOUND.
* Require exactly one non-null definition or bundle for register and update. Use the pin's `.JSON_Object` scalar for literals, nested variables and output. Reject arrays and strings at coercion. Check finite values, duplicate keys, valid text, depth at most 10 counting the root as one and recursively sorted compact encoding at most 512 KiB. Enforce tighter engine and plan budgets first. Reject invalid definitions, including identity changes, before writing. Register takes ID from the admitted document, defaults active and rejects true overwrite even though the fixture forwards it. Publish initial activation atomically. Update preserves activation. Definition update and delete require a nonblank revision despite SDL nullability.
* Bundle update forbids a client revision and requires a trusted resolver's revision and matching ID. Blank, NUL, untrusted or unresolved references give UNSUPPORTED_BUNDLE_REFERENCE. Neither LOCAL_PATH nor MANAGED_REFERENCE grants access. Never open a client path. No implicit resolver from consolidation.
* Copy the full error enum and fixed messages from `registry/output.rs` once. Keep optional error IDs null as in Rust. Domain failures carry one error and empty list or null detail. Rejected mutations have both flags false and null workflow. Success has accepted true and the committed entry except null on delete. Always return false overwritten and empty retirement for these three. Success errors are empty. Preserve DUPLICATE_WORKFLOW for duplicate registration, REGISTRY_CONFLICT for stale state, FORBIDDEN for missing host authoring and REGISTRY_IO_FAILURE for definite storage failure. Keep bearer rejection, schema errors and scope denial outside domain data.

## Authority and publication invariant

For every request prefix a read or refusal performs zero writes. One accepted mutation publishes exactly one authorized catalog transition. No stale request may publish even if bytes match again. No protected field may escape without its own grant and confirmed owner.

1. Keep the authenticated `noko workflow serve --catalog` listener, private descriptors, deadlines and attempt limits. Require the same live host principal, verified authority and mounted operation at authorization, dispatch and commit. Read covers queries. Operate requires Author for register and update, Author plus Delete for legacy delete. Keep existing catalogDelete rights unchanged. Preserve independent activation, deactivation, consolidation and dependency grants. Never infer permissions from source or a token's spelling.
2. Put reusable typed root registration in `odin/cataloggraphql`. Supply caller-owned schema storage, operation descriptors with kind, argument, result and grants, and typed host callbacks. Share registry types with flowapi once per mount. Keep strict activation requirements in its existing adapter. Keep flowapi free of catalog and storage, catalog free of GraphQL and the registration package free of CLI and database handles. Compose in the Darwin catalog host. Keep `executeWorkflow`, activation, deactivation, consolidation, existing aliases and strict catalog modes intact. No main host, definition editor or task changes. Borrow schema and context through unmount, inputs through dispatch. Copy results into the response arena before releasing owned rows. Release pins, handles and buffers on every exit.
3. Use production odin-graphql validation and authorization across the document. For new fields use `execute_json` and a pure probe before dispatch. Authorize underlying names through aliases, fragments and directives. Follow the two equal-size selection probes in [atomic lifecycle](noko-catalog-atomic-lifecycle.md) for protected definition output. Require Read and Source before loading it. Never expose raw prompts or issue unverifiable retain handles. Reject mixed writes or multiple effective mutation roots before effects. Keep `execute_single_json` on strict routes. Support the paired historical read where both roots are authorized. Never route by scanning text or retry a denied resolver.
4. Catalog owns the pure decision and existing admission, writer guard and Hako SQLite transaction. Bind origin `authority/id` and revision `authority/id/N` with the shared canonical codec. N is the positive current generation, distinct from content version and Rust byte hash. Check live head, exact generation, branch ownership, claims, pins, layout and limits under the writer lock. Never refresh a stale witness. Use one fresh internal request key per unkeyed publication. Preserve audit, receipt, history and branch rules. Check overflow, escaped response size, allocations, cancellation and readback before commit. Roll back definite failure. Quarantine uncertain commits and require reopen evidence before retry. Never report uncertain publication as rejection.

## Execution evidence and open differences

Read the exact authenticated owner's durable snapshot. Bind an explicit operator-selected private runtime store and run permission to the catalog host before listening. A catalog path, run number or shared local label alone proves no ownership. Use canonical run IDs and confirmed read-only runhost access. Invalid, absent and foreign IDs return null without errors. Storage failure gives a GraphQL error with message `Unable to read workflow execution` and extension code `EXECUTION_READ_FAILED`. Preserve execution order with one selected label or null and one execution ID per recorded execution. Never launch, repair or infer history from today's plan.

The current `runhost.session_snapshot_read` confirms root ID and cause only. The catalog listener has no runtime store binding today. Require a real owned read and selected sessionId success. Refuse unsupported selected fields explicitly if persisted name, workflow ID, labels or node execution IDs cannot be proved. Record missing error extension support separately. Never invent empty lists, IDs or labels. Full summary parity stays open until the historical selection succeeds.

The current plan admits local documents such as `noko-local-v1`. Rust agent bundles, principal-bound `$nokoRetain` and `$rielaRetain` round trips, safe authoring projection and trusted bundle resolution need actual support. Refuse unsupported forms and record each gap. Do not simulate a Rust agent or substitute raw source. Keep multi-write Rust fixture dispatch outside the single-publication contract. Report tighter transport limits and any unavailable metadata or selection separately.

## Acceptance after approval

* Pin `workflow_registry_schema.rs` paired list and detail, nested `workflows { workflowId }`, `workflow { name }`, `errors { code message }`, aliased failures, malformed objects, whole `$input: RegisterMutableWorkflowInput!` and `$definition: JSONObject!`. Test wrong kind, unmounted fields in unselected operations, forged principals, revoked grants, protected aliases, skipped fields, fragments and capacity boundaries. Exercise registration from an external importing package and check transitive imports.
* Replay `host_registry_provider.rs` with `$d: JSONObject!`, `$origin: String!` and `$revision: String!`. Capture actual originId and definitionRevision, update, replay stale, deactivate and delete at the unchanged revision. Test duplicate, tombstone, foreign origin, swapped ID, stale delete, concurrent winner, inactive registration and retain abuse. Separate original fixture incompatibilities from a successful admitted local round trip.
* Drive the actual CLI over authenticated loopback with isolated synthetic Hako SQLite roots. Restart after success and refusal. Compare independent persisted heads, activation, versions, receipts, history, schema and high water. Count writer calls and changes to detect even rolled-back rejected writes. Test corruption, allocation failure and owner substitution. Verify real owned `workflowExecution(workflowExecutionId: $id) { session { sessionId } }` reads in both literal and `$id: String!` variable forms, null results for absent, invalid and foreign IDs, storage-failure errors, and explicit refusal of unproved fields `transitions`, `workflowName`, `workflowId` and `nodeExecutions`. Record the historical `phase6_domains_http/execution_routes.rs` and `execution_launch/resume_fixtures.rs` `transitions { when }` parity test expecting `primary` then `null`, along with `workflowName`, `workflowId` and `nodeExecutions` parity, as an open gap until runhost persists that evidence.
* In Lean prove for all decision inputs that publication implies live authority, exact grants, valid input, capacity and fresh operation-specific state, and refusal preserves state with zero writes. Cover register absence and update or delete equality separately. Model independently in Quint with deterministic init, grant loss, reads, register, conflicting update, stale delete, successful delete and reopen. Record all inputs and compare result, visibility, generation, live bit and writes after every step through the production Odin decision. Require a real stale-check mutant to fail at the expected step. Keep minimized regression traces under tests. Proof and bounded replay do not establish SQL or transport behavior.
* Add `verify:graphql-catalog-roots` to normal mise test dependencies with checked and optimized native runs, fatal bad memory, proof, replay, negative control and loopback. Preserve all prior tasks, assertions, counts, mutants and guards. Use pinned tools, private runs per AGENTS and `.raven` for generated material. Verification owns scope and diff checks, the new gate, `test:catalog` and `verify:catalog-lifecycle`. Record final exits and complete log paths. The coordinator owns integration. Independent Neon review checks P0/P1 product behavior, hardcoding, readability, proofs and test integrity and lists remaining gaps separately.
