# Named instances and console authority

First design only. Read-only design review must explicitly approve this contract before edits. All gates remain open. Keep the generation admission contract and the independent instance and console gates. The extensions below supersede the draft restrictions on configuration, equal scopes and single-row publication only where stated.

## One definition

Rust revision `a5e62e1` separates the instance directory from workflow selection. The store saves `workflowScope` beside the definition. The GraphQL composition drops it when redacting the definition. Preserve the stored selector across all views in Odin. Keep the existing explicit private root and profile. Never infer either from the environment.

* Within one root compare (profile, instance scope, identity) byte for byte. Use the existing bounded public identifier checks. Bind each reader to one project or user partition. Reject a conflicting scope before lookup. No implicit merged lookup. Rust's project-first `all` lookup remains outside this mount.
* Store `workflowScope` independently as auto, project or user. Structured create defaults to auto. Existing flat creates retain their launch scope default. Decode old rows under their old equal-scope rule. Check the image version before conversion. Preserve row revisions, tombstones and admitted digests. Refuse ambiguous images. Never derive the output selector from `item.scope`.
* `odin/instances` owns the sole definition and configuration API for CLI, GraphQL and host loading. Keep Hako SQLite handles private. Extend the same locked image and guarded write. No second config file, Turso or changes to unrelated local settings. Require the operator-selected Compute plan and matching workflow ID and authorized selector. Bind the resolved source separately from the requested selector. Reject unresolved or ambiguous selection. Changing workflow or selector requires fresh admission of the resulting pair. Refuse unsupported rebinding before writing.
* `odin/instances/decision` owns pure comparisons and patch decisions. After validation check existence, exact expected row revision, then capacity and overflow. Start unused keys at zero. Count tombstones toward 4096. Increment once per accepted mutation through signed 64-bit maximum. Delete clears payload. Recreate requires the tombstone revision. Guard by full key, prior state and revision under the writer lock. Require exactly one change. A refusal leaves every row intact. Roll back before publication on failure. Report indeterminate after uncertain replacement or lost success output. Reopen and inspect before retry.

## Wire and visibility

Use one host composition rule in `odin/cmd/noko` for routine, provider and instance roots. Register unique operation kind and field pairs with their required capability and source. Reject collisions. Mount only explicitly granted fields. Preserve existing domain policies. Bind the authenticated request principal to this listener, profile, partition and applicable generation. Verify loopback Host, bearer and generation before admission. Check principal identity, field, mode and scope before dispatch. Read covers queries. Operate is required for mutations. Keep one-shot read and write mounts disjoint. No request can select a principal, file, grant or controller. Denial consumes no read ticket and invokes no store or inventory callback.

Use pinned GraphQL coercion, validation, selection and encoding. The Rust instance roots return opaque JSON. Existing typed selections cannot share a return type with JSON. Keep the existing typed mount and add an explicit launch-selected JSON schema for historical nesting. Share one decoder and service. Never infer the schema from query text.

| Root | Historical arguments | Value under the root |
| --- | --- | --- |
| `workflowInstances` | optional scope, workflow, workflowScope | ordered array of redacted definitions |
| `workflowInstance` | identity, optional scope and workflowScope | redacted definition |
| `createWorkflowInstance`, `updateWorkflowInstance` | one required `input` of type `JSON!` | redacted definition |
| `deleteWorkflowInstance` | identity, optional scope and workflowScope | identity and removed |

Keep typed list pagination and removal revision. Accept structured create and update on the typed mount too. Reject mixed flat and structured forms. In `instance_decode` treat optional `.Null` as absent. Reject missing or null required values. Match workflow exactly. Treat supplied read or delete workflowScope as a selector constraint. Never broaden visibility. Keep mandatory canonical decimal `ifRevision` in mutation input or on delete. Historical writes without a precondition must fail explicitly. Document this compatibility gap. Never truncate a JSON list to one typed page.

Require identity and a workflow on create. Require identity on update. Accept optional scope, workflowScope, displayName and configuration. Preserve omitted fields and null optional patches. Merge environmentVariables and defaultVariables by key. Merge nodePatches by node and supplied member. Replace supplied workingDirectory, environmentFilePath and environmentResolution as units. Reject unknown configuration fields, wrong types, duplicate keys and excess bounds. Require a string map for environmentVariables with ASCII names matching `[A-Za-z_][A-Za-z0-9_]*`. Validate both writes before service dispatch. Store supported values privately. Never execute sources or open configured paths. Until a field has bounded durable round-trip support and safe projection, refuse it explicitly and list the gap. Environment map persistence and partial merge are mandatory.

Return identity, workflowId, optional sourceIdentity and displayName, and nested configuration. Include both scopes and row revision in the Odin projection. Replace configuration.environmentVariables with sorted names. Omit environmentFilePath. Exclude raw values, private instructions, paths and credentials from public output, traces and diagnostics. Do not expose the session projection. Keep typed plan metadata. Use fixed errors. Invalid environment names give `invalid_input` and `invalid environment name`.

## Loaded publication and live observation

`odin/consoleview` owns pure validation, lookup and masking. `odin/consolehost` joins a complete committed partition snapshot to host metadata and real controller bindings by full key and admitted workflow. The trusted parent authorizes a load. Copy the safe projection from the instance service. Never accept a second caller-authored definition. A write changes stored state only. An explicit successful load makes that version visible. Bind console identity to the selected partition so `id` equals definition identity. Carry both scopes through the join and expose them on the instance projection.

Require a fixed nonblank profile, unique canonical IDs, exact metadata and controller key sets and distinct underlying handles bound to their IDs. Validate before map insertion. Atomically swap the entire ordered publication only for a nonnegative GraphQL Int revision strictly greater than its predecessor. Allow zero first. Reject stale, partial, aliased or overflowing candidates without disturbing the prior publication. Row revision, publication revision and generation are independent.

`Gen_Serve` retains control and `odin/servingadmission` owns generation transitions. Capture the publication and actual controller observations under synchronization at one valid read grant. Release locks before inventory or SQLite IO. Recheck owner, generation, ticket and publication before returning. Discard superseded results. Settle and release on every path. Retire only the matching generation. Preserve close leases, queue and start checks, stop and reap, increasing generations and credential rotation.

* `consoleInstances` returns profile, revision and items. `consoleInstance(identity)` returns profile, revision and nullable item. An authorized miss is successful. Include workflowId, name, verified source and launch metadata. Environment entries have name, isSet true and masked `********`. Required names have present true for configured keys and null otherwise.
* Only a bound controller with no active generation gives stopped, inactive, null generation and admissionOpen, and zero counts. Live observations give running, decimal generation, actual admissionOpen, running and queued counts. Closed admission can still be active. Transport counts describe that reader only. Never infer activity from a row or invent a controller.
* `opsOverview` returns profile, revision, instances, workflows, workflowsTruncated, runs and runsTruncated. Preserve workflow steps with transitions, nodes and stepsTruncated. Preserve run instanceId, sessionId, workflowId, status, currentStepId, activeStepIds and updatedAt. Require fresh authorized inventory bound to publication, generation and request ordinal. Check each graph, source, membership and confirmed session receipt including revision and chain. Only explicit complete empty evidence gives empty runs. Live inventory can change at fixed revision.

The current single-reader grant and one-workflow reply cannot establish fleet coverage. Require a real host refresh path, multiple distinct controller observations, multiple workflows and multiple runs in one bounded publication before replacing `ConsoleQuery`. Retain framing, deadlines and fencing. Fail closed on unavailable evidence. Never duplicate the reader across rows.

Console denial gives `UNAUTHENTICATED`. Missing publication, failed observation or unavailable inventory must give null data and `errors[0].extensions.code` equal to `CONSOLE_UNAVAILABLE` with message `console unavailable`. Keep other resolver failures distinct. At pin `081c612`, `Resolver_Error` offers only None and Failed. The fixed Error_Code encoder lacks this code. Require a supported per-request typed resolver error carrying a safe message and extension code through execution and serialization. Keep exact wire assertions open until available. Distinguish the existing generic RESOLVER probe from the unavailable case. No handwritten GraphQL parser, response rewriting, dependency edits or weakened expectation.

Borrow inputs through return. Copy SQL columns before stepping and plan summaries before release. Allocate results with the caller allocator and release once after arena copy. Own publications through the last reader. Fence callbacks before join. Release partial allocations, statements, locks, pipes and tickets on failure or cancellation.

## Acceptance before merge

1. Reconcile main from current source. Insert one exact `instance` branch calling `instance_main(args[2:])` after work. Preserve specialist, delegation, every existing registry line and route in order. Keep `workflow serve --generation G --runtime N --store ROOT` and its appended `--console PROFILE` variant. Leave operator tables and `odin/operator/tests/check.py` to their owner. Preserve every incoming source and task. Only the integrator adds `verify:instance-console` once to mise and once to test dependencies. Preserve prior ordering, flags, Sonnet 5.6 and all pins including Miko `7d9eb47`.
2. Build the pinned real CLI in debug and `-o:speed`. Run both journeys in each mode. Use private synthetic definitions and Hako SQLite. Create A by CLI and B by authenticated loopback structured mutation in one partition with different workflows and opposite workflow selectors. Reopen between calls. Compare CLI show and list, configuration API, both query roots and persisted revisions. Patch A by variable and B by inline input. Change one environment key, add another, retain an omitted key and label, then rename alone. Check private values by equality without printing them. Retry stale updates and delete. Verify unchanged state. Delete at current revision and recreate through CLI. Probe same identity in another scope and profile.
3. Load both real rows into the authenticated console host. Compare list, detail and overview against the stored keys, scopes, names and masks. Update while serving. Show old publication until refresh, stale refresh refusal and successful newer refresh without restart. Check two workflows and two verified runs, changing inventory at fixed revision, stopped and live controllers, close, retirement and late completion. Reject missing, replayed and mismatched inventory. Restore valid evidence and read again. A model or canned parent reply alone cannot pass.
4. Exercise all eight roots, nullable filters, aliases, wrong types, unknown fields, invalid names including empty, leading digit, dash, equals and non-ASCII, and valid underscores. Check missing and wrong grants, denied read, read-only mutation, cross-domain and generation mismatch with zero downstream calls. Scan outputs for synthetic sentinels. Probe malformed image, allocation failure, competing writers, interrupted publication and restoration. Check help exits zero, bad arguments exit two before IO and operational failure exits one. Vary IDs, revisions and counts to catch constants.
5. Prove in warning-free pinned Lean 4.36.0 that for valid live updates full key equality and equal expected revision below maximum permit exactly one increment and preserve omitted fields. Prove mismatch leaves state unchanged and valid publication replaces exactly on first or strictly newer bounded revision. Run boundary examples including zero, equality and maxima. Keep existing proofs intact. These claims exclude persistence and transport.
6. Model two keys, grants, patch presence, tombstones, publication, tickets, generation and inventory in Quint. Record operation and inputs after each action. Use deterministic acceptance and refusal witnesses. Avoid reserved names and parenthesize action predicates. Replay from init through public production decisions using inputs alone. Compare state, reason, effects, visibility and counts after every step. Reject mutants dropping scope, replacing omitted keys, accepting stale equality on publish, bypassing authorization or observing retired state. Retain seed and minimized replayable regression under tests.
7. Use independent Odin consumers, private import refusal probes, transitive dependency checks and checked memory tests. Keep pure packages free of host, GraphQL, storage and provider imports. Verify production call paths. Use an int local before converting length differences. Run only pinned foreground checks. Resolve the build root before changing HOME. Use its private run directory for TMPDIR, TMP and TEMP. Isolate fixture HOME, XDG, databases, binaries and traces in distinct private Raven run subdirectories. Use only fixture-owned loopback children and synthetic grants. Reap them and clean only created paths. No live services, personal data or external access.

Verification owns the supplied diff, vet, manifest and scoped four-task gate. The coordinator owns integrated `mise run test`. Require complete log paths and exit statuses. Missing tools, incomplete logs, unsupported wire behavior or missing production journeys keep acceptance open.

## Implementation status

This increment does not complete the contract. Acceptance stays open.

Implemented and awaiting verification

* `noko instance` is routed from main.
* The store keeps `workflowScope` and a private environment map. An older image is converted by the next write.
* Partial updates keep omitted variables and labels. Another workflow or selector is refused as `Unsupported`.
* Optional null arguments are omitted.
* `serve --historical` mounts the older JSON shapes with the shared decoder. The typed mount is unchanged apart from the new `environmentVariables` field.
* `verify:instance-console` covers the merge proof, the model, production replay, mutants and a two-instance CLI and loopback journey.

Open work

* Console roots still publish the one definition from the launch frame. They do not read the instance store. There is no refresh path, multi-instance publication, multi-workflow overview or two-instance console journey. Keep `ConsoleQuery` in place until these exist.
* `CONSOLE_UNAVAILABLE` needs a typed resolver error with a caller code in the pinned GraphQL library. No response is rewritten.
* The shared composition and principal boundary across routine, provider and instance roots is not built.
* Only `environmentVariables` is supported in `configuration`. The server refuses `defaultVariables`, `nodePatches`, `workingDirectory`, `environmentFilePath`, `environmentResolution` and `sourceIdentity`.
* The typed mount does not take structured input. The CLI cannot set variables.
* Invalid environment names report `InvalidInput`. The older `invalid_input` code and `invalid environment name` message are not reproduced.
* Historical writes without `ifRevision` fail.
* The existing instance error body is assembled by the host because the library cannot carry a domain reason.
* The model does not cover grants, tickets, generations, inventory, tombstones or two keys for partial updates.

Integration notes

* The operator registry and `odin/operator/tests/check.py` do not list `instance`. Their owner must add it.
* `verify:instance-console` is appended once to the test dependencies.
* A converted store cannot be read by an older binary.
