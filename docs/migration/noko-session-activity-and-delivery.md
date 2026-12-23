# Session activity and local delivery

First design against `227bcc6`. Require explicit approval from independent read-only design review before edits to implementation. No gate has run for this design. Keep the directory, session views, activity, loop evidence, manager messages and runtime contracts and their independent checks. Review the refinements below together.

## One host

Resolve `odin/cmd/noko/main.odin` from the integration source. Retain every old line in order. Insert four exact branches in the existing Darwin `workflow serve` hook. Test length before comparing only `args[3]`. Pass the full mode tail. Keep catalog precedence and the old fallback. Never scan for a new mode. Preserve the candidate session health, graphql and gql helpers, list, latest and workflow manager commands including both retry spellings.

| Leading mode | Authority and owner |
| --- | --- |
| `--session-directory` | One local list through `sessiondirectory` and the confirmed scan in `runhost` |
| `--session-activity` | One health read or the existing progress grant through `sessionview` and `runhost` |
| `--loop-views` | Only the sealed definition and explicit run and revision map through `loopviews` |
| `--manager` | One read, send, replay or retry through `managerpolicy` and `managerjournal` |

### Directory launch mixtures

Leading dispatch changes two incoming expectations in `tests/session_directory/check.py`. Reconcile only these two cases in `usage_cases`.

| Arguments after `workflow serve` | Dispatched mode and required stderr |
| --- | --- |
| `--runtime 1 --store ROOT --once --session-directory` | Runtime, exactly `RUNTIME_SERVE_USAGE` |
| `--catalog --session-directory` | Catalog, exactly `CATALOG_SERVE_USAGE` |

Both still require exit 2, empty stdout, unread stdin and no bind. Also assert an unchanged store. Every leading `--session-directory` mixture still requires `DIRECTORY_SERVE_USAGE`. Do not add a scan to satisfy the old expectation.

Keep coercion, projection and one-shot lifetime in the command package. Use the pinned GraphQL planner for direct requests and HTTP. Keep pure decisions free of transport, storage and test imports. Runhost lends one verified image under its existing guard. Check ownership, committed head, binding, chain and final identity before publication. Discard the entire affected result on drift. Keep SQLite handles private to the journal. Copy retained columns and arguments before releasing their owners. Free caller-owned results once on every path. Check lengths in native int before unsigned conversion. Reject order, allocation and response overflow.

## Admission invariant

Every published value belongs to the authenticated launch tuple and a confirmed revision. Every effect additionally requires a live matching write grant. Freeze subject, root, operation, run set and applicable revisions before serving. No request supplies authority. Rust `a5e62e1` checked Read for views and manager reads and Operate for manager writes. Its view loader allowed trusted local or Admin access across owners. Never translate that into a grant across local roots. Bind manager claims to owner and execution even on receipt hits.

Reject bad launch forms with exit 2 before stdin, bind or storage. Keep help offline. Preserve Host, bearer, one attempt, generation, deadlines, retirement and wiping. Authentication failure returns HTTP 401. Validate document, variables, scalar syntax and ranges before data demand. Preserve planner errors. Rust used `scope_insufficient` at its scope check. Preserve owner hiding below the grant. Never turn a missing row into an empty success.

### Refusal codes by host

Planner errors keep their existing form on every host. Domain refusals differ by host as follows.

| Host | Invalid domain argument | Outside the grant |
| --- | --- | --- |
| Loop views | `INVALID_INPUT` | `FORBIDDEN` |
| Manager | `INVALID_INPUT` | `scope_insufficient` for an ungranted root |
| Directory | Existing `RESOLVER` for limit, status and after | Existing denial |
| Activity health | `FORBIDDEN` for every sessionId other than the granted one, including malformed text | Same `FORBIDDEN` body |
| Session views | Unchanged | Unchanged |

Directory keeps its incoming contract. Activity keeps one identical body so it cannot disclose existence. Record both as differences from a general input error.

The pinned engine has no `INVALID_INPUT` code. The loop host therefore returns the fixed body `{"data":null,"errors":[{"message":"Invalid loop view argument","extensions":{"code":"INVALID_INPUT"}}]}` with outcome Rejected and engine code Resolver. Allocate it through the request allocator and return `Out_Of_Memory` if that fails. Do not change the vendor package.

Loop input is invalid for a sessionId or baselineSessionId that is not a canonical positive u64, a workflow that is not 64 lowercase hex characters, an unknown status or gateDecision and a limit outside 1 through 50. Check authentication first. Then validate all expanded roots, then check grants. Any invalid root refuses the whole batch with no store open. A canonical ungranted run and a well formed foreign digest remain `FORBIDDEN`.

In `odin/cmd/noko/loop_server_darwin_test.odin` move six entries of `loop_denied_documents_open_no_store` to an invalid input table. They are sessionId `02`, workflow `00`, status `done`, gateDecision `needs_work`, limit 0 and limit 51. Each must equal the exact fixed body with zero opens. Add a foreign 64 character digest to the denied table. All other entries stay.

Authorize every expanded root including aliases, fragments, skipped and unselected occurrences. Recheck on resolution. In `directory_server_execute_proc` clamp a local copy to `root_fields = 1` for both mount and execute even under wider caller limits. Keep the single-root restrictions on progress, health and manager. Preserve bounded multi-root loop batches. Preflight the whole batch before reads. Guard failed filter decoding in `loop_page_value` before `loop_demand_all`. Preserve input errors through settlement. Publish no partial batch.

## Read comparisons

The historical GraphQL session and loop resolvers returned non-null JSON scalars. Compare their composed values separately from typed Odin selections. Freeze exact field sets, types, nulls, aliases and errors in independent expectations. Do not claim scalar and object documents are interchangeable.

* Rust `workflowSessions(workflow,status,limit)` filtered owner-visible snapshots by authored workflow ID and serialized status before descending creation time and default ten. Keep the local `[SessionSummary!]!` with string sessionId, workflowId and status. Match the verified top-level ID across definitions. Sort by boot bytes ascending, start milliseconds descending and numeric ID ascending. Locate positive canonical u64 `after` within the filtered order. Exclude it, then take 0 through 64 rows, default ten. A missing cursor is unavailable. Reject mixed-boot latest.
* Map Succeeded to completed, Cancelled to cancelled, other known terminal failures to failed and no cause to nonterminal in the directory. Rust also distinguished created, running and suspended. Refuse those filters without evidence. Loop status uses the cause name or incomplete. Progress retains its nullable cause. Test one confirmed run across these projections. Never infer activity from a cause. Record the three vocabularies in the compatibility report.
* Keep exactly one `sessionProgress` root definition, resolver and projector, as specified in the next section. Keep the old argument-free code and view envelope and family and result behavior. Do not grant children or expose another root through health. Rust accepted sessionId and includeChildren on progress. Neither is accepted here. Record that difference.
* Mount `sessionHealth(sessionId: String!)` as an object with non-null String sessionId and backendActivity and non-null object progress. Project only selected fields from the same confirmed read. Keep the historical bare JSON health request via a compatibility schema over that read. Choose by pinned plan validation before IO. Never retry execution after denial or failure. Keep scalar compatibility formatting separate from the typed schema. Preserve the existing full helper and compatibility output tests. Preserve genuine nullable engine, terminal and latestBackendEventAgeMs. No event gives unknown. A confirmed age through 30000 ms gives active, through 180000 gives quiet, then stalled-suspect. Use checked signed 64-bit milliseconds. Distinguish damaged evidence from absence.
* Rust `loopEvidence(sessionId)` projected a manifest with sorted execution steps. Rust `loopSessions` returned snapshot and gate pairs ordered newest first. Both list and `loopWorkflowStats` filtered workflow ID, status and any gateDecision before truncation at default 50. Count sessions and all their gates on that same page. Preserve the typed local evidence and summary objects, committed closure order, numeric run order and limit 1 through 50. Null filters mean omitted. Keep the existing `workflow` digest grant separate from authored workflowId. Resolve an authored filter only from verified source within that grant. Never equate equal names with equal definitions. Reject unavailable identity. Compare two definitions sharing a name. Preserve `loopEvidenceDiff` over gate decisions only, as in the Rust structural comparison. Require both authorized IDs and compatible policies. Test a step-only change, a missing gate side and a foreign baseline.

## One progress schema and read path

`views_server_darwin.odin` owns the only `SessionProgressView` field table, the only `sessionProgress` resolver and the only progress projector. A launch mounts one profile of that table. The type name is the same in each.

| Profile | Launch | Mounted view fields |
| --- | --- | --- |
| Views | `--session-views --allow progress` | sessionId, revision, terminal, engine |
| Compatibility | `--session-activity --allow progress` and the progress helper | All 18 keys |
| Health | Typed `sessionHealth.progress` | sessionId, revision, terminal, status, engine, latestBackendEventAgeMs |

The Views profile is unchanged, so selecting any other key there still fails validation.

The activity server for a progress grant delegates to an embedded views server in the Compatibility profile. It has no progress schema or resolver of its own. Its adapter keeps the injected `Activity_Read_Proc`, stores the one report and returns the view and code through the existing `Views_Read_Proc` shape. The profile takes an optional age from that same report. It never samples a second read or clock. Keep the existing test entry points and read counters as thin wrappers.

Both paths reach `progress_view_read` in runhost. Views calls it through `session_view_read`. Activity calls it through `session_activity_read`, which adds one clock sample.

Health uses the same projector with the Health profile. `session health` text, both helpers and the bare health document use the Compatibility profile.

### Durability of the 18 keys

| Key | Source in this confirmed read | Compatibility value | Typed health |
| --- | --- | --- | --- |
| sessionId | Confirmed run ID | Value | Selectable |
| revision | Committed head | Value | Selectable |
| terminal | Confirmed receipt cause | Cause or null | Selectable |
| status | Same cause | Cause or null | Selectable |
| engine | Recovered monitored chain | Object or null | Selectable |
| latestBackendEventAgeMs | Committed observation time and one clock sample | Int or null | Selectable |
| parentSessionId | No parent in the view | null | Absent |
| workflowId | Authored ID is not verified by this read | null | Absent |
| previousStatus | Only the confirmed head is projected | null | Absent |
| failureKind | No taxonomy beyond the cause | null | Absent |
| currentStep | No step name in the view | null | Absent |
| currentStage | No stage in the view | null | Absent |
| newExecutionCount | Engine attempts are a different count | null | Absent |
| effectiveStepBudget | Engine allowance is a different quantity | null | Absent |
| gateVisitCounts | Review evidence has a separate grant | null | Absent |
| activeBackend | No backend name in the view | null | Absent |
| createdAt | An observation time is not creation time | null | Absent |
| updatedAt | An observation time is not update time | null | Absent |

A null in the last twelve rows means this read does not supply the value. It is the legacy compatibility shape that the incoming gates assert. It makes no claim about the run. The typed object removes these keys, so selecting one fails validation before IO. Populating one later needs a verified source and a new review.

### Absent authorized runs

Both health documents return `SESSION_NOT_FOUND` when the granted run has no directory in a valid store. The body is `{"data":null,"errors":[{"message":"Session not found","extensions":{"code":"SESSION_NOT_FOUND"}}]}`. Emit it only after the one read reports `absent` and the session settles live. Every other refused read stays `RESOLVER`, including a `Missing` code without `absent`. An ungranted ID stays `FORBIDDEN` with no read. The progress envelope keeps code `MISSING`.

In `tests/session_activity/check.py` let `refused` take the expected health code. Only the `absent run` case changes to `SESSION_NOT_FOUND`. In the Odin activity tests keep the existing refusal loop and add an absent report case and a revoked session case.

## Manager comparison and durable effects

Use the following Rust `manager.rs` oracle. Result members are required unless marked optional. Add the legacy result names beside the local additions binding, order, duplicate and status. Test legacy names directly even when binding is also selected.

| Root and historical type | Historical fields |
| --- | --- |
| managerSession, nullable ManagerSessionView | session and messages as non-null JSON |
| sendManagerMessage, SendManagerMessagePayload | accepted Boolean, managerMessageId, workflowId, workflowExecutionId and managerSessionId strings, parsedIntent list of ManagerIntentSummary, createdCommunicationIds and queuedNodeIds string lists, optional rejectionReason string |
| replayCommunication, ReplayCommunicationPayload | sourceCommunicationId, workflowExecutionId, replayedCommunicationId and status strings |
| retryCommunicationDelivery, RetryCommunicationDeliveryPayload | communicationId, activeDeliveryAttemptId and status strings |

### Pinned local GraphQL schema

```graphql
type Query { managerSession(managerSessionId: String, afterOrder: String, limit: Int): ManagerSession }
type ManagerSession { workflowId: String!, workflowExecutionId: String!, managerSessionId: String!, revision: String!, messages: [ManagerMessage!]!, hasMore: Boolean!, nextOrder: String! }
type ManagerMessage { communicationId: String!, order: String!, operation: String!, sourceCommunicationId: String, successorCommunicationId: String, reason: String, message: String!, managerNodeExecId: String, attachmentRevision: String, revision: String!, status: String! }
type ManagerIntentSummary { kind: String!, targetId: String, reason: String }
type SendManagerMessageResult { accepted: Boolean!, managerMessageId: String!, workflowId: String!, workflowExecutionId: String!, managerSessionId: String!, parsedIntent: [ManagerIntentSummary!]!, createdCommunicationIds: [String!]!, queuedNodeIds: [String!]!, rejectionReason: String, binding: ManagerBinding!, duplicate: Boolean!, order: String!, status: String! }
type ReplayCommunicationResult { sourceCommunicationId: String!, workflowExecutionId: String!, replayedCommunicationId: String!, status: String!, duplicate: Boolean! }
type RetryCommunicationDeliveryResult { communicationId: String!, activeDeliveryAttemptId: String!, status: String!, duplicate: Boolean! }
```

`ManagerBinding` and the three input types keep their current fields. `managerSessionId` on the query becomes nullable. Null or omitted returns `{"data":{"managerSession":null}}` without opening a store. Invalid text stays `INVALID_INPUT`. The launch still requires its managed run and grant.

The Rust `session` and `messages` JSON scalars are declared incompatible. `ManagerSession` has no `session` field and `messages` is a typed page. The local result and input type names stay as listed even where Rust names differ. Local workflowId is the committed definition digest, not the authored ID. Rust actions and attachments inputs are not accepted. A validation error is the required behavior for them.

The empty intent and queue lists and the null rejection are true results of a local send. The shared projection serves the CLI too, so CLI JSON gains the same keys. The preflight widest reply includes them.

Rust intent has required kind and optional targetId and reason. Simple send returned true, one created ID, empty intent and queue lists and null rejection. Both requeues returned queued. Use actual persisted IDs. Distinguish queue admission from current delivery state. Never report a provider wake. Fail unsupported projections explicitly. A missing owner claim returns null. Historical omitted or null managerSessionId also returned null. Never infer an ID from another claim.

The local manager tests require delivered on successful replay and retry. Preserve that result for confirmed inbox delivery. Record this difference from queued in the compatibility report. Never switch status based on the selected siblings. Exercise null and missing claims, direct send fields alongside binding, replay workflowExecutionId and retry attempt identity.

Rust required workflowId and workflowExecutionId plus communicationId for requeues. It allowed optional key, manager ID, message, node, actions, attachments and reason where applicable. Keep local write fences. Require workflowId, workflowExecutionId, managerSessionId, ifRevision, idempotencyKey and message or communicationId. Reject absent or null slots 0 through 5. Treat absent and null identically for send slots 6 onward and requeue reason at 6. Validate supplied node and attachmentRevision against committed evidence. Reject unsupported actions or attachments. Keep the local definition digest binding explicit.

Rust had no manager cursor. In `manager_read` treat null and absent afterOrder and limit as omitted. Default to zero and two. Accept canonical decimal strings from zero through signed 64-bit maximum and Int limits 1 through 2. Read strictly greater orders ascending from one snapshot. Verify nextOrder and hasMore across reopen, empty and final pages.

1. Preflight the widest selected reply without IO. Under run ownership and Hako SQLite immediate transaction recheck grant, owner, workflow and claim. Only an admitted initial send may create a namespace or claim. Hide missing execution, wrong workflow and missing source as `SESSION_NOT_FOUND`. Reject inconsistent claims with `MANAGER_SESSION_MISMATCH`.
2. Rust checked terminal before receipt lookup for requeues and after lookup for send. All three GraphQL mutations reject terminal work with `SESSION_TERMINAL`, including identical and changed repeats. This covers HTTP and the in-process `manager_server_execute_proc` path. Enforce it in a pure `managerpolicy` procedure named `admit` that takes the channel, Command or GraphQL. It calls the unchanged `decide`. For GraphQL on terminal work it replaces a replayed receipt or `IDEMPOTENCY_CONFLICT` with `SESSION_TERMINAL`. Shape, workflow and claim refusals keep precedence. `Manager_Call` carries the channel into `managerjournal.execute` for both admission points there. The GraphQL host sets GraphQL. The standalone command sets Command and keeps its read-only historical send receipt lookup. That lookup cannot publish or resume. Do not change `decide`, `Ledger.lean`, the existing Quint model or `tests/manager_control/check.py`. Keep the late pending receipt regression and both terminal requeue refusals.
3. For live runs compare owner, execution, operation, key and normalized request. A matching receipt reuses its ID without another publication. Changed content or stale new work gives `IDEMPOTENCY_CONFLICT`. Require a delivered source for replay and an unspent durable failure for retry. Copy the original payload. Consume the failure and link its successor atomically with publication, receipt and next order. Roll back all on refusal.
4. Commit pending before delivery. Atomically insert one linked inbox row and mark delivered. A confirmed delivery refusal persists failed and returns `CONTINUATION_FAILED`. Distinguish this committed failure from a rejected request. Resume pending delivery only under the existing live revision fence. Reopen and reconcile uncertain commits before acting. Fail closed with `SESSION_CONTROL_UNAVAILABLE` on unverifiable state. Project only from the committed receipt. No provider continuation, synthetic success or run mutation.

## Acceptance and handoff

Keep all incoming tasks and prior dependencies in order. Add only `verify:session-activity-delivery` once to the test aggregate alongside each incoming gate once. Run its integrated suite against the same full Noko CLI built in debug and `-o:speed` with established flags, Sonnet 5.6, pinned GraphQL `081c612`, Miko `7d9eb47` and Hako SQLite. No Turso, pin, operator, registry or unrelated proof changes.

The only changes to incoming expectations are the two directory usage cases, the six loop entries and the absent health run. Each asserts an exact new result. List them in the handoff.

* Exercise every mode and named root through production direct execution and authenticated one-shot loopback. Compare exact stdout, exit, HTTP status, data and error codes. Include misplaced flags, mixtures, aliases, variable nulls and omissions, required nulls, invalid subfields, a wider directory callback, duplicate roots and a bad loop filter with zero demands. Verify old controls and progress. Vary IDs, owners, clocks and messages to catch constants. Check health at both thresholds and one millisecond above each.
* Check the typed health object and rejection there of each of the twelve keys. Check the null values in the 18 key compatibility object, the unchanged Views profile and an absent run in both health documents.
* Check null and omitted managerSessionId. After a run ends, repeat each identical GraphQL mutation over HTTP and in process. Require `SESSION_TERMINAL` with unchanged rows, then require the CLI send receipt.
* Use synthetic confirmed runs and actual journal files. Inspect independent SQLite rows after process restart. Compare claims, orders, receipts, failures, links, inbox and run bytes before and after refusal. Cover same IDs in two roots, changed keys and bodies, terminal repeats for each operation, interrupted commits, failed delivery, retry twice and reopen. Restore fixture evidence and repeat a valid read. Check allocation failure, leaks, rollback and cleanup. Keep fault injection separate from stock binary evidence.
* Compile independent public consumers. Check transitive imports with the package dependency helper and negative private access probes. Keep transport and Hako out of pure consumers. Check linked dependencies separately.
* Run warning-free Lean proofs with no placeholders. Prove strict cursor exclusion and bounded prefix, inclusive age boundaries, that terminal or unauthorized mutation admission never publishes even on a key hit and that GraphQL admission on terminal work never returns a receipt. Evaluate zero, equality, successor and maximum cases against production comparisons. The theorem covers decisions only.
* Model grants, revisions, terminal state, channel, filtered orders, claims, receipts, pending, failed, spent and delivered rows in Quint. Record inputs and operation from init onward. Require deterministic witnesses for refusal, crash, reopen and reuse. Replay inputs through public production decisions and compare all observables after each step. Reject mutants for inclusive cursor, early limit, widened grant, missing terminal fence and double retry. Preserve minimized divergences under tests. Keep existing models and independent gates intact.
* Resolve the configured build root before changing HOME. Use a fresh private run with isolated TMPDIR, TMP and TEMP. Separate Raven build, trace and fixture directories. Confine HOME, XDG, databases and synthetic loopback processes to owned fixtures. No real users, services, secrets, external traffic, symlink roots or broad cleanup. Reap children and remove only owned artifacts.

## Integration notes

No compiler, proof, model or test run is claimed here. The verification node runs every gate.

* `main.odin` adds the four leading serve branches, `session health`, the two helper spellings and `workflow manager`. Every earlier line stays in order.
* `views_server_darwin.odin` owns the progress table, its three profiles and the projector. The activity server delegates progress to it.
* `managerpolicy.admit` carries the channel rule. `decide`, `Ledger.lean` and the existing manager model are unchanged.
* `verify:session-activity-delivery` is the one new task. Its model, proof, replay and CLI check live in `tests/session_activity_delivery`. It also runs the new host tests that the incoming name lists do not include.
* Changed expectations are the two directory usage cases, the six loop entries and the absent health run.
* Terminal GraphQL repeats run over HTTP and in process. The in-process test uses the production execute procedure and the real ledger with synthetic run evidence.

## Compatibility report

* Directory status is completed, cancelled, failed or nonterminal. Loop status is the cause name or incomplete. Progress status is the nullable cause. Legacy created, running and suspended filters are refused.
* `sessionProgress` accepts neither sessionId nor includeChildren.
* Loop `workflow` is the committed definition digest. An authored workflow ID is refused as invalid input.
* `loopEvidenceDiff` compares gate decisions only.
* `ManagerSession` has a typed message page instead of the `session` and `messages` JSON scalars. Local input and result type names stay. Actions and attachments inputs are refused.
* Successful replay and retry report delivered where the legacy service reported queued.
* Directory argument errors stay `RESOLVER`. Activity health answers `FORBIDDEN` for any other sessionId.

## Gate ownership

Verification owns the diff, vet, combination and seven scoped gates. The coordinator owns `mise run test`. Record pinned identities, commands, exit status, complete log paths, seeds and remaining gaps separately. Missing prerequisites, incomplete logs, unsupported required state or incompatible preserved tests leave acceptance open. Never replace a failing assertion with a weaker one.
