# Five local task commands

Integrated design revision against the joined tree at `87cbcbec` with pinned
Hako SQLite and `odin-graphql`. Noko uses SQLite with no Turso, and all agent
providers stay behind Miko. This revision reconciles the two independently
checked branches for `noko task list|show|run|answer|decide`: real offline
foreground `noko task run` execution (`nktaskrun46`) and answer schema
validation, continuation packet verification, completion and guard evidence,
malformed filtered reads, typed dry-run output, historical Rust-shaped fixtures
and `TaskCommand` proof extensions (`nkanswerfix46`). Implementation waits for
independent Neon approval of this revision. Only Neon may revise this design,
and a separate reviewer must approve each revision.

## Source and boundary

Use `a5e62e1a` in `src/commands/work/task.rs`,
`src/commands/work/task/{local,run,claimed}.rs`,
`crates/core/noko-work/src/{task,model,attempt,workspace}.rs`,
`crates/core/noko-work/src/workstore/{handover,start,cancel,orphan,launch,report,terminal_policy,transition,request}.rs`,
`crates/core/noko-work/src/handover/{answer_schema,continuation,builder}.rs`,
`crates/core/noko-work/src/decide/{completion,guard,applier}.rs` and
`noko-surface/src/catalog_rows.rs`. Pin behavior from
`tests/integration/cli_{work_task,success_task,work_task_cross_workflow}.rs` and
the fixtures in `tests/work_task_support/mod.rs`.

Join only `list`, `show`, `run`, `answer` and `decide` plus their help in
Darwin `task_main`. Keep all other routes and grants intact, including
`task reconcile --expired-leases`.

These IDs address legacy `work_tasks`, including `task-1`. Signed board
assignments, bound Park questions and takeover receipts cannot stand in for
those rows. A legacy answer reserves takeover and grants no GraphQL
continuation, launch or transfer authority. `run` never consumes an answer
reservation and never expands command or agent authority. Attribution
(`--principal`, defaulting to `local`) cannot supply authority. Preserve
[answerTask](noko-graphql-answer-task.md),
[packets](noko-task-handover-packets.md),
[attempts](noko-task-attempt-lifecycle.md) and
[work control](noko-graphql-work-control.md).

Reuse [reconciliation](noko-task-reconcile.md) and its local resolver for
private XDG or HOME config, admitted `[paths].database` and the default
`$HOME/.noko/nokoapp/sessions/runtime-message-log.sqlite`. As an explicit local
extension accept one `--local-root BASE` on each verb, selecting
`BASE/sessions/runtime-message-log.sqlite` directly as in history reads.
Require absolute private owned paths with no link traversal. Never fall back
after refusal. Keep `--store ROOT --topic TOPIC` on its existing routes. Use
pinned Hako SQLite, compatible work generations 13 through 15 and read-only
discovery. Never create a missing store or open a shadow ledger. Noko uses
SQLite only and no Turso backend.

### Package and file ownership

Keep pure decisions, schema validation, typed record decoding, completion and
guard evaluation, continuation verification, workflow graph parsing and run
decisions strictly separated from SQLite and Darwin host code:

* `odin/taskcommand/` (pure; no SQLite, runstore, taskreconcile, vendor or host
  imports):
  * `args.odin`, `json.odin`, `decide.odin`, `schema.odin` and `decimal.odin`
    for CLI grammar, canonical JSON, human decision/answer pure transitions,
    Draft 2020-12 offline schema validation and exact base-10 decimal math.
  * `record.odin`, `completion.odin` and `continuation.odin` for typed Rust
    record decoding (used by `run --dry-run`, continuation guard comparison and
    acceptance evaluation), completion/guard evaluation and continuation packet
    and graph verification.
  * `run_decide.odin` and `run_workflow.odin` for pure `run` admission,
    settlement, cancellation, abort and fenced-recovery decisions and offline
    registered workflow graph parsing, composition and loop convergence.
* `odin/taskreconcile/local/` (SQLite storage and locking):
  * `sqlite_darwin.odin` and `tasks_darwin.odin` own shared read-only opening,
    `read_tasks`, `Writer` immediate-transaction lifecycle, `Task_Row`,
    `task_row` and the package-private attempt helpers (`Attempt_Row` including
    `launch_phase`, `latest_attempt` and `accept_clear`) used by
    `task_run_darwin.odin`. `tasks_darwin.odin` must not redeclare
    `Answer_Source`, `Answer_Input` or `answer_task` (owned by
    `answer_darwin.odin`) or `Decide_Input` or `decide_task` (owned by
    `decide_darwin.odin`).
  * `answer_darwin.odin` owns `answer_task` and continuation packet SQLite
    verification.
  * `decide_darwin.odin` owns `decide_task` and completion/guard SQLite loading
    for `--accept`.
  * `task_run_darwin.odin` and `reconcile_darwin.odin` own `run` storage
    transactions (`run_workflow`, `run_admit`, `run_child`, `run_record`,
    `run_renew`, `run_cancel`, `run_abort`, `run_settle`), descendant
    cancellation (`end_descendants`) and fenced-attempt reconciliation
    (`fence_orphan`, `reconcile_fenced`).
  * Integration note on fenced-attempt recovery in `decide`: `nktaskrun46`
    added atomic `reconcile_fenced` recovery for `.Reject` and `.Rerun` inside
    `decide_task`, while `nkanswerfix46` extracted `decide_task` into
    `decide_darwin.odin` without that recovery step. Inside the six-file
    reconciliation boundary, `odin/cmd/noko/task_commands_darwin.odin` can
    route CLI `.Reject`/`.Rerun` through an atomic fenced-recovery + decision
    transaction in `tasks_darwin.odin` (preserving rollback on any refusal and
    delegating `.Accept`/`.Cancel` to `decide_task`); direct package-level
    calls to `decide_task` on fenced attempts (such as
    `odin/taskreconcile/local/task_run_darwin_test.odin`) require that same
    atomic recovery inside `decide_darwin.odin` when `decide_darwin.odin` is in
    edit scope.
* `odin/cmd/noko/` (Darwin CLI host):
  * `task_commands_darwin.odin` owns `task_command_main` and the `list`,
    `show`, `run --dry-run`, `answer` and `decide` host handlers.
  * `task_run_darwin.odin` and `task_run_service_darwin.odin` own foreground
    `run` orchestration, signal handling and the offline local workflow adapter.

## Observable CLI

Use `noko task VERB`. `list` takes no ID and each other verb takes one ID.
Allow options around the ID, separate values, repeated switches as a set and
last value for repeated historical value options. Reject unknown and misplaced
options, `--scope`, `--working-dir`, non-list `--output`, missing values and
bad arity before IO. Pin usage exit 2 and Rust diagnostics including
`incorrect task identifier arguments`, `unexpected task argument`,
`unknown option --NAME` and `--NAME requires a value`. Invalid config also
exits 2. Domain and IO failures exit 1 with a stable stderr line and no success
output. Keep secrets and payloads out of diagnostics. Success exits 0 with
newline-terminated records and empty stderr.

* `list` takes `--output text|json`, positive checked `--limit N`, `--state`,
  `--intent` and `--workflow`. Reject bad formats with
  `invalid task output format` and bad limits with
  `--limit requires a positive integer`. Apply all supplied exact matches on
  `state`, `intentId` and referenced workflow name before limiting in ascending
  ID order. Absent fields cannot match. Default text prints stored payloads one
  per line. JSON prints one recursively key-sorted object with a `tasks` array
  of decoded payloads. Fail closed with `invalid task payload` (exit 1, empty
  stdout) on any malformed or non-object `payload_json` in JSON mode or whenever
  any filter (`--state`, `--intent` or `--workflow`) is supplied in text mode.
  Never silently drop corrupt rows during filtering.
* `show ID` prints just the stored payload. Missing database, table or row
  gives an empty list or `task not found` for show and preview. Corruption and
  access failures never count as absence.
* `run ID --dry-run` decodes the stored payload into the typed `Task` record in
  `odin/taskcommand/record.odin` (`decode_record`), even when the task is not
  runnable. Reject missing required fields, wrong field types or invalid enum
  values with `invalid task payload` (exit 1). Re-serialize only the known typed
  `Task` fields in canonical Rust field order (`plan` immediately after
  `instruction`), omitting unknown stored members and recursively sorting keys
  inside `plan.temporaryWorkflow.definition`. Reads and preview leave files,
  timestamps, sidecars and runtime state untouched.
* `run ID` without `--dry-run` resolves and executes the registered workflow in
  the foreground. Remove any unconditional execution refusal. Unrunnable tasks
  and plans whose workflow is not registered or uses unsupported node or plugin
  kinds fail with `task is not runnable` and exit 1 before any write.
* `answer ID --question Q` selects the first supplied source in Rust order
  `--answer-json JSON`, `--answer-file PATH` (bounded regular local JSON),
  `--text S`, `--option S`, `--use-default`. `--text` and `--option` produce
  JSON string values. Never retry another source on error. Remove the hardcoded
  object-only precheck so `schema_validate` enforces the actual question
  `answerSchema` for every source including `--text`, `--option` and
  `--use-default`. When a `userInputRequired` question has no `answerSchema` or
  a null `answerSchema`, default the schema to `{"type":"object"}`. Pin
  `work store not found`, `handover not found`, `--question is required`, the
  `invalid answer JSON` prefix, `an answer is required`,
  `question has no default answer` and `answer does not match`.
* `decide ID` requires one distinct choice among `--accept`, `--reject`,
  `--rerun`, `--cancel` and `--expected-version V`. Preserve exit 1 for
  `select one decision`, `--expected-version is required` and
  `invalid expected version` on failed unsigned 64-bit parsing. Allow
  `--decision-id D` for human decisions, generating a fresh ID if omitted.
  Cancel creates no decision. Both writes accept `--principal P` as attribution
  defaulting to `local`. Attribution cannot supply authority.

## Dry-run projection parity

`odin/cmd/noko/task_commands_darwin.odin` delegates `run ID --dry-run` to
`taskcommand.decode_record(task, .Task, arena)` in
`odin/taskcommand/record.odin`, matching pinned Rust
`a5e62e1a:crates/core/noko-work/src/{task,model,workspace,decide/completion}.rs`
in canonical field order while validating required fields, field types and enum
values and dropping unknown stored members.

* Top-level `Task` field order is `id`, `intentId`, `parentId`, `dependsOn`,
  `title`, `instruction`, `plan` (immediately after `instruction`), `context`,
  `completion`, `guard`, `director`, `trigger`, `owner`, `state`, `version` and
  `fence`.
* `Plan` fields are `kind` and `workflow` (for `workflow`) or `kind` and
  `temporaryWorkflow` (for `temporaryWorkflow`). `WorkflowReference` fields are
  `name`, `scope` and `workflowDefinitionDir`. `TemporaryWorkflow` fields are
  `name` and `definition`, with `definition` keys recursively sorted at every
  nesting level.
* `ContextBinding` fields match Rust (`kind`, `root`, `base_revision`,
  `isolation`, `write_scopes`).
* `CompletionContract` fields are `gates`, `verification`, `acceptance` and
  `requiresHumanAccept`.
* `GuardPolicy` fields are `inactivity`, `convergence`, `budget`,
  `onViolation`, `lease` and `handover`.
  * `LeasePolicy` fields are `ttlMs` and `heartbeatMs`.
  * `HandoverPolicy` fields are `onWaitSignal`, `checkpoint`, `sinks` and
    `publish`. `CheckpointPolicy` fields are `kind` and `intervalMs`.
    `HandoverSinkConfig` fields are `kind`, `remote`, `path` and `command`.
    `PublicationPolicy` fields are `remote`, `branchTemplate`,
    `branchAllowlist` and `allowCreateBranch`.
* `DirectorPolicy` fields are `deterministic`, `agentWorkflow` and
  `humanEscalation`. `DeterministicDirectorRules` fields are
  `rerunOnAdapterFailure`, `rerunOnNodeTimeout`, `rerunOnInactivity`,
  `recoverOnGateRejection` and `handoverOnInactivity`. `EscalationPolicy`
  fields are `escalateOnGuardViolation` and `escalateAfterFailedAttempts`.
* `TaskTrigger` fields are `kind`, `cron`, `timezone` and `bindingId`.
* `OwnerAssignment` fields are `identity` and `lane`.

## Durable effects

Recheck identity, owner, grants, version, fence and applicable evidence inside
each immediate transaction. Keep indexed columns and payloads in sync. Reject
overflow, stale or ambiguous input and conflicting replay. Roll back every
partial write on any refusal (zero writes on refusal). Print a receipt only
after confirmed commit. Reuse existing exact replay checks wherever receipts
exist.

### Answer schema validation

`odin/taskcommand/schema.odin` validates answers against the offline Draft
2020-12 subset from `a5e62e1a` `handover/answer_schema.rs`, failing closed on
any unsupported keyword.

* Normalize JSON numbers into exact base-10 decimals in
  `odin/taskcommand/decimal.odin` (sign, normalized digits and exponent) with no
  floating-point rounding loss. Use exact decimal equality inside recursive
  `json_equal` for `const`, `enum` and `uniqueItems` so `1`, `1.0` and `1e0`
  compare equal and `-0` equals `0`. Use exact decimal checks for
  `"type": "integer"` (zero fractional part), `minimum`, `maximum`,
  `exclusiveMinimum`, `exclusiveMaximum` and positive finite `multipleOf`
  divisibility.
* Support `type` as either one valid type name or a non-empty array of unique
  valid type names (`null`, `boolean`, `object`, `array`, `string`, `number`,
  `integer`).
* Support annotations (`$schema`, `$id`, `$comment`, `title`, `description`,
  `default`, `readOnly`, `writeOnly`, `deprecated`, `examples`), local JSON
  Pointer `$ref` (`#` or `#/...` with strict `~0`/`~1` escape checks, target
  resolution and cycle rejection), `$defs` and `definitions`, combinators and
  conditionals (`allOf`, `anyOf`, `oneOf`, `not`, `if`, `then`, `else`), object
  keywords (`required`, `properties`, `additionalProperties`, `minProperties`,
  `maxProperties`, `dependentRequired`, `dependentSchemas`, `propertyNames`)
  and array keywords (`items`, `prefixItems`, `minItems`, `maxItems`,
  `uniqueItems`, `contains`, `minContains`, `maxContains`).
* Keep schema validation depth bounded by `MAX_JSON_DEPTH`. Reject any unknown
  or unimplemented keyword (including regex keywords `pattern` and
  `patternProperties` unless a bounded offline matcher is ported) with
  `unsupported answer schema`, and record unported keywords accurately in
  `tests/task_command/GAPS.md`.

### Answer and continuation packets

Answer loads the latest packet from `work_handovers` by descending `createdAt`
then `id` and never searches backward on failure. Verify `PACKET_MAX_BYTES`,
version 1, `contract.guardPolicy`, `taskId`, `sinks` and canonical SHA-256
digest, and require `status == "sealed"`.

When `contract` contains `continuation`, verify all continuation invariants
before admitting the answer, failing closed with `handover digest mismatch` on
any mismatch.

* Stage packet check (`continuation_packet_ok`) requires `variables` to be `{}`
  and `metadata` to contain at most `_nokoWorkDefaultTimeout` equal to
  `{"version":1,"mode":"none"}`, matching `contract.continuation` schema 1 with
  provenance `source: "claimedWorkHost"` and `class: "workDefaultTimeout"` when
  present. Require `contract.guardPolicy` to decode as a canonical `GuardPolicy`
  with no `handover` policy and no `inactivity.heartbeatBackends`. Enforce the
  closed key sets on `contract` (`guardPolicy`, `resumeStepId`, `variables`,
  `metadata`, `remainingSteps`, `continuation`) and on the packet root
  (`version`, `contract`, `sinks`, `digest`, `id`, `taskId`, `intentId`,
  `fromAttemptId`, `fromSessionId`, `generation`, `createdAt`, `reason`,
  `workflow`, `progressNote`), require `sinks` to be empty, require `workflow`
  to be a single-key object with string `workflowId`, and verify `reason` (fixed
  operator or inactivity reason with no `progressNote`, or `userInputRequired`
  or `userPresenceRequired` with an exact two-key object and valid authored
  envelope).
* Guard policy check (`continuation_guard_matches`) loads `work_tasks` for
  `task_id` and requires canonical `task.guard` to equal `contract.guardPolicy`.
* Authenticated graph check (`continuation_graph_ok`) loads the source attempt
  admission from `workflow_execution_admissions` joined with
  `workflow_execution_owners` and `work_attempts` matching `fromSessionId`,
  `fromAttemptId`, `taskId` and `workflow.workflowId` with `kind` in
  `('workStart', 'workTakeover')` (bounded to 8 MiB, loading no execution
  payloads or credentials), materializes steps and transitions, computes the
  non-empty reachable suffix from `contract.resumeStepId` and requires
  `contract.remainingSteps` to match that exact suffix.
* Suspended session step check (`continuation_step_ok`) requires
  `work_handovers.session_id == fromSessionId` and requires
  `workflow_runtime_snapshots` for `fromSessionId` with `status == "suspended"`
  and matching `workflowId` to have `currentStepId == contract.resumeStepId`.

Match exactly one question in `questions` or in `reason.question` when
`questions` is absent. Validate the resolved answer (including `--use-default`)
against `answerSchema` without hardcoded object-only rejection. For `waiting`
tasks only, append one human answer decision, one `handoverAnswer` evidence row
and one unconsumed takeover reservation bound to `packet.digest` and
`version + 1`. Advance `version` once to `scheduled`, preserve `fence` and
return sorted JSON with `state` and `taskId`. A repeat cannot schedule twice.

### Decide, completion and guard evidence

Decide loads the latest attempt by descending `generation` for the task.

* `cancel` checks `version == expected` (`task version conflict`) and session
  existence, then sets `pending = 1` in `work_cancellations` only if neither
  `pending` nor `pending_handover` is set. Leave `work_tasks`, `version` and
  `fence` unchanged and record no decision.
* `accept`, `reject` and `rerun` require matching `version`, unique latest
  attempt superseded by the current `fence`, no prepared or running attempt, no
  active lease, no unconsumed reservation and no pending cancellation.
* `accept` strictly requires `needsDecision` with a `reconciled` attempt and
  evaluates real completion and guard evidence inside the transaction following
  `a5e62e1a` `terminal_policy.rs`, `completion.rs` and `guard.rs`:
  * Read `work_evidence` for `(task_id, attempt.session_id)` where `kind` is
    `gate` or `verification` in `rowid` order, reading inline `payload` or
    `payloadRef.inline`. Decode full `GateResult` (checking
    `blockingFindingCount` consistency when present) and compact gate records
    (`gateId`, `stepId`, `stepExecutionId`, `decision`, `blockingFindingCount`).
    Require non-empty IDs and matching `stepId` for declared gates. Any corrupt
    or step-mismatched gate row invalidates gate history and clears recorded
    gates so an older pass is never uncovered.
  * Read `work_findings` for `task_id`. Map severity (`low` or `informational`,
    `medium`, `critical`, defaulting to `high`) and status (`resolved`,
    `dismissed`, defaulting to `open`). Any open `high` or `critical` finding
    blocks its required gate or blocks task completion directly.
  * When `task.completion.acceptance` is non-empty, load the attempt session
    from `workflow_runtime_snapshots`, require at least one required gate,
    match each required gate's latest completed execution with `acceptedOutput`
    against the latest gate evidence `stepExecutionId` and require
    `/loopGate/acceptance/met == true` (and `gate.acceptance.met != false` when
    present).
  * Evaluate completion over `attempt.outcome` and the recorded ledger. Require
    `sessionStatus == "completed"`, every required gate accepted on its latest
    record with empty `blockingFindings` and no open blocking finding, every
    required verification passed on its latest record, no other open blocking
    findings and acceptance met when declared. Admit human acceptance only when
    the verdict is `Satisfied` or `Unmet([HumanAcceptRequired])`.
  * Evaluate guards over the attempt's `workflow_runtime_snapshots` snapshot
    and all prior attempts for `task_id` in ascending `(generation, attempt_id)`
    order. Account for `budget` (`maxTotalTokens`, `maxWallClockMs`,
    `maxProposals` counting `proposeWorkflowChange` rows in `work_decisions`
    while failing closed on corrupt decision payloads, and `maxAttempts`),
    `convergence` (`maxGateVisits` and `maxRepeatedFindingRounds` over
    chronological gate history, failing closed when gate history is invalid or
    blocking finding identities are unavailable) and `inactivity` (missing fact
    when any execution in the snapshot is still `running`). Any missing guard
    fact, guard violation or exhausted attempt budget refuses `decide --accept`.
* `reject` and full `rerun` accept either `needsDecision` with a `reconciled`
  attempt or a `running` task whose unique latest attempt is `terminal` with
  `launch_phase = 'fenced'` and `superseded_by_fence = task.fence` (with no
  active lease and no pending cancellation), atomically reconciling that fenced
  attempt to `reconciled` and the task to `needsDecision` via
  `reconcile_fenced` in the same immediate transaction before applying the
  human decision. Any refusal rolls back the reconciliation as well as the
  decision. `accept` never recovers a fenced attempt.
* `accept` yields `succeeded`, `reject` yields `failed` and full `rerun` yields
  `scheduled`. Record `work_decisions` and `work_decision_applications` once,
  advance `version` once and retain `fence`. Return sorted JSON with `decision`
  and `taskId`.

## Full task run execution

Real `noko task run ID` composes the public APIs of `odin/taskcommand`,
`odin/taskattempt`, `odin/taskreconcile` and `odin/taskreconcile/local` with a
dedicated local workflow execution adapter in
`odin/cmd/noko/task_run_service_darwin.odin` backed by the registered SQLite
workflow catalog. It never calls `@(private)` entry points in `odin/runhost`
and never invokes `runhost.catalog_main`. It never fabricates completion or
skips execution. It never expands command or agent authority.

### Pinned Rust workflow schema and local adapter

`odin/taskcommand/run_workflow.odin` and
`odin/cmd/noko/task_run_service_darwin.odin` parse and execute the pinned Rust
workflow schema in `a5e62e1a:tests/work_task_support/mod.rs`.

* A registered catalog row in `workflows` carries `definition_json` and
  `payloads_json`. `definition_json` must be a JSON object with `id == name`,
  a non-empty `nodes` array and a non-empty `steps` array of unique step IDs,
  plus optional top-level `transitions` and `loops` arrays. `payloads_json`
  must be a JSON object.
* Every entry in `nodes` must have a unique non-empty `id`. A node is either an
  inline plugin object (`kind == "plugin"`, `pluginId`, `version == "1"`,
  `config` object) or a `nodeFile` reference resolved strictly from
  `payloads_json` by filename key (never from the host filesystem). Supported
  built-in local plugins are `noko/json-compose` and `noko/handover-request`.
  Any other node kind or plugin (including `nodeType == "command"`,
  `kind == "agent"` or unknown `pluginId`) is refused cleanly at preflight with
  `task is not runnable` and zero store writes.
* Every entry in `steps` has a unique non-empty `id`, a `nodeId` matching a
  defined node, and optional per-step `transitions`. Top-level `transitions`
  entries carry `fromStepId` and `target`. Both inline step transitions and
  top-level transitions are normalized into one typed step graph.
  * Local transitions carry `toStepId` (directly or under
    `target.kind == "local"`) and optional loop/branch guard metadata. Every
    `toStepId` must name an existing step in the same workflow.
  * Cross-workflow call transitions carry `toWorkflowId`, `toStepId` and
    optional `resumeStepId` (directly on the transition object or under
    `target`). Every `resumeStepId`, when present, must name an existing step
    in the caller workflow. Preflight resolves `toWorkflowId` transitively
    through the same read-only `workflows` catalog lookup with cycle and depth
    guards, verifies that the callee is valid and verifies that `toStepId`
    exists in the callee workflow.
* Built-in local plugin and loop semantics are deterministic and offline.
  * `noko/json-compose` evaluates `config.payload` (resolving `{{name}}` string
    tokens against current session variables, failing on unknown variable
    names), merges object keys into session variables and records canonical
    `acceptedOutput` and `outputDigest`.
  * `noko/handover-request` reads `config.reason` (`userInputRequired` or
    `userPresenceRequired`), `config.question` or `config.presence` and
    optional `config.resumeStepId`. It persists the step execution, writes the
    normalized handover metadata to the session snapshot, updates the snapshot
    to `status = "suspended"` and stops execution cleanly for handover
    settlement.
  * Loop constructs (either a bounded back-edge transition or a `loops` entry
    with `maxIterations` and an `until` convergence check) execute up to
    `maxIterations`, rechecking lease liveness on every iteration. When the
    loop does not converge within `maxIterations`, it persists the final step
    execution, updates the session snapshot to `status = "failed"` with
    `failureKind = "loopNotConverging"` and stops for settlement (exit 3).

### Required SQLite tables and storage contracts

`noko task run` operates against the single resolved SQLite store
(`runtime-message-log.sqlite`, under both default config and `--local-root`).
It uses these tables and columns.

* The 12 existing `work_*` tables in `tests/task_command/schema.sql`, plus
  optional `work_handover_requests` retired on terminal save when present.
* Registered workflow catalog table `workflows(id TEXT PRIMARY KEY,
  definition_json TEXT NOT NULL, payloads_json TEXT NOT NULL, digest TEXT NOT
  NULL, source_kind TEXT NOT NULL, source_scope TEXT, active INTEGER NOT NULL,
  revision INTEGER NOT NULL)`. Additional historical package columns
  (`source_store_root`, `source_package`, `source_package_version`,
  `created_at`, `updated_at`) are accepted and preserved.
* Runtime snapshot and execution tables matching `reconcilestore` in
  `odin/taskreconcile/local/reconcile_darwin.odin` and
  `tests/task_reconcile/schema.sql`.
  * `workflow_runtime_snapshots(session_id TEXT PRIMARY KEY, root_session_id
    TEXT NOT NULL, parent_session_id TEXT, header_json TEXT NOT NULL)`
  * `workflow_runtime_executions(session_id TEXT NOT NULL, ordinal INTEGER NOT
    NULL, root_session_id TEXT NOT NULL, payload_sha256 TEXT NOT NULL,
    PRIMARY KEY(session_id, ordinal))`
  * `workflow_runtime_payloads(root_session_id TEXT NOT NULL, sha256 TEXT NOT
    NULL, payload BLOB NOT NULL, PRIMARY KEY(root_session_id, sha256))`
  * `workflow_session_claims(session_id TEXT NOT NULL, generation TEXT NOT NULL,
    owner TEXT NOT NULL, phase TEXT NOT NULL, execution_id TEXT,
    PRIMARY KEY(session_id, generation))`
  * Optional `workflow_nested_invocation_refs(invocation_key TEXT,
    root_session_id TEXT, payload_sha256 TEXT, role TEXT)` written for nested
    callee invocations when present.

Every `workflow_runtime_snapshots.header_json` object includes `sessionId`,
`rootSessionId`, `parentSessionId`, `workflowId`, `status`, `failureKind`,
`createdAt`, `updatedAt`, `_rielaExecutionCount` and `_rielaExecutionWitness`.
`_rielaExecutionWitness` is the 64-character lowercase hex SHA-256 of the JSON
array formed by joining the ordered canonical execution payloads with commas
inside brackets, matching `reconcilestore.witness_of`. Every execution payload
persisted in `workflow_runtime_payloads` includes canonical sorted keys
`acceptedOutput`, `backend`, `completedAt`, `executionId`, `failureKind`,
`outputDigest`, `status` and `stepId` (with `failureKind` and `completedAt`
explicitly present as `null` or string) so `reconcilestore.cancel_child` and
witness verification always accept them.

`work_leases.credential_digest` is SQLite `TEXT`. Hash the 32-byte random
`lease_credential` with `taskattempt.sha256` and encode the resulting 32-byte
digest as 64 lowercase hexadecimal characters before storing or comparing it.
Hash the 32-byte random `launch_token` the same way into `launch.tokenDigest`
and zero both secret byte arrays via `mem.zero_explicit` before returning.

`reconcilestore.end_descendants` in
`odin/taskreconcile/local/reconcile_darwin.odin` walks active descendant
sessions both by `workflow_local_fanout_waves` and by
`workflow_runtime_snapshots` (`parent_session_id` and `root_session_id`),
cancelling every non-terminal child session and releasing its
`workflow_session_claims`, bounded by `MAX_DESCENDANTS`.

### Execution stages

1. Read-only preflight, version hygiene and lease policy validation.
   Open the resolved SQLite store read-only without creating or modifying any
   file. Missing store, missing `work_tasks` table, missing task, state other
   than `ready` or `scheduled`, or any plan other than `plan.kind == "workflow"`
   with a non-empty `plan.workflow.name` fails immediately with
   `task is not runnable` and exit 1 with zero writes.
   Validate `task.version` as a canonical non-negative base-10 integer within
   `i64` bounds (rejecting signs, leading/trailing garbage, fractions or
   overflow) before calling `run_admit`.
   Parse and validate `task.guard.lease` (`ttlMs` and `heartbeatMs`, defaulting
   to `300_000` ms and `15_000` ms when absent). Require positive integer
   milliseconds with `heartbeatMs < ttlMs` and nanosecond conversion within
   `i64` bounds, failing closed before any write if invalid.
   Validate `plan.workflow.scope` (`auto`/absent, `project`, `user`, else
   `invalid workflow scope`). Check that the `workflows` table exists and an
   active matching row exists. Parse and validate the workflow graph and walk
   all transitive `toWorkflowId` callees and their entry `toStepId` values with
   cycle and depth guards. Any missing, inactive, cyclic, invalid or
   unsupported workflow fails preflight with `task is not runnable` and zero
   store writes.

2. Atomic start admission, rerun invariants, claim and lease fencing.
   Install `SIGINT` and `SIGTERM` handlers via `task_run_watch_signals`, which
   atomically resets `task_run_interrupted` to `false` on entry and returns the
   prior signal handlers so the caller restores them via `defer`.
   Open one immediate SQLite transaction through `reconcilestore.Writer`,
   `task_row` and `latest_attempt`, holding the runstore owner lock and
   verifying file identity before commit.
   Recheck inside the transaction that indexed columns match `payload_json`,
   version matches the preflight version with headroom (`version <= MAX_COUNTER
   - 2`), fence has headroom (`fence <= MAX_COUNTER - 2`), no prepared or
   running attempt exists, no active lease exists, no unconsumed reservation
   exists and no pending cancellation exists. Never consume an answer
   reservation in `run`. Check dependencies, local placement and guard
   preconditions.
   If a prior attempt exists, enforce all rerun invariants:
   * `row.state` must be `"scheduled"` (not `"ready"`).
   * The prior attempt must be the unique latest attempt for the task (no other
     attempt with `generation >= prior.generation`), must be `reconciled`, must
     have `superseded_by_fence == row.fence`, and must have `prior.generation <
     MAX_COUNTER`.
   * The latest row in `work_decisions` for this task (ordered by `rowid DESC
     LIMIT 1`) must be a human full rerun decision (`producer == "human"`,
     `kind.kind == "rerun"`, `kind.from_step_id` null or absent, and any
     `kind.fromStepId` also null or absent) targeting `(prior.id,
     prior.session)`, must have a matching row in `work_decision_applications`
     with `toVersion == row.version`, and every evidence ID in `caused_by` must
     exist in `work_evidence` for `(task_id, prior.session)`.
   Evaluate all admission guards through the pure typed decision in
   `odin/taskcommand/run_decide.odin` before writing any row.
   Generate fresh cryptographically random `session_id`, `attempt_id`,
   `decision_id`, `claim_generation`, 32-byte `launch_token` and 32-byte
   `lease_credential`.
   Atomically insert the initial `workflow_runtime_snapshots` row in `created`
   status, the canonical `work_attempts` row at `generation = prior + 1` (or 1)
   with `entry` (`{"kind":"start"}` or `{"kind":"rerunFromStep","stepId":null}`)
   and `launch` (`phase`, `tokenDigest`, `reservedAt`, `updatedAt`), the active
   `work_leases` row at `fence = old_fence + 1` with lowercase hex
   `credential_digest` and `expires_at = now + ttl_nanos`, placement and
   workflow evidence, and the active `workflow_session_claims` row. Insert the
   runner `start` decision into `work_decisions` ONLY on initial start (skip it
   on rerun). Advance `work_tasks` once to `state = "running"`,
   `version = old_version + 1` and `fence = old_fence + 1`, keeping indexed
   columns and `payload_json` in sync. Commit before any step runs.

3. Foreground execution, lease liveness and busy-lock retry.
   Execute the preflighted workflow graph in the foreground inside
   `odin/cmd/noko/task_run_service_darwin.odin` using the validated `ttl_nanos`
   and `heartbeat` policy.
   Wrap store-busy writes (`"work store owner is busy"`) in a bounded retry
   loop with short backoff that checks `task_run_interrupted` and the local
   lease deadline before each retry, refusing to sleep past lease expiry.
   Before the first step, advance the root snapshot to `running` guarded by the
   live lease. Walk steps following the normalized transition graph.
   * For `noko/json-compose`, compose `config.payload` against session
     variables, update variables and commit the canonical execution payload.
   * For `noko/handover-request`, persist the execution payload, update the
     snapshot to `suspended` with the handover payload and return cleanly for
     handover settlement.
   * For a cross-workflow transition (`toWorkflowId`, `toStepId`,
     `resumeStepId`), insert a child `workflow_runtime_snapshots` row with
     `parent_session_id` and `root_session_id`, execute the callee starting at
     `toStepId` under the same live-lease checks, persist child executions and
     optional `workflow_nested_invocation_refs`, merge callee output and resume
     at `resumeStepId` when present.
   * For bounded loops, check lease liveness and heartbeat renewal on every
     iteration and fail with `failureKind = "loopNotConverging"` when
     `maxIterations` is reached without convergence.
   Renew `work_leases.expires_at` using the validated `ttl_nanos` before each
   step and whenever elapsed monotonic time reaches the validated `heartbeat`
   interval, inside an immediate transaction verifying active lease, fence,
   digest, unexpired timestamp, matching task fence and no pending
   cancellation. Track whether the stop reason was pending cancellation, signal
   interruption, lease loss or execution error.

4. Cancellation handling, atomic abort recovery, settlement and exit codes.
   Never settle prematurely and never report success on queueing, launch, lost
   ownership, cancellation or uncertain settlement.
   * Pending cancellation path. When the live lease owner observes
     `work_cancellations.pending != 0` (either during renewal/recording or on
     abort), invoke an atomic cancellation settlement transaction in
     `odin/taskreconcile/local/task_run_darwin.odin` (`run_cancel`). While the
     exact live `(session_id, fence, state = "active", credential_digest)` still
     owns the running attempt, cancel active descendants, mark the root snapshot
     `status = "cancelled"` and `failureKind = "cancelled"` via
     `save_terminal`, reconcile the attempt to `state = 'reconciled'`,
     `launch_phase = 'settled'`, `superseded_by_fence = new_fence` with
     canonical `outcome` (`sessionStatus: "cancelled"`,
     `failureKind: "cancelled"`, `gateResults`, `costs`), release `work_leases`
     and `workflow_session_claims`, retire `work_cancellations`
     (`pending = 0, pending_handover = 0`), record outcome evidence and advance
     `work_tasks` to `state = 'cancelled'`, `version + 1`, `fence + 1`. Exit 1
     with stderr diagnostics and no stdout receipt.
   * Execution failure, signal or lease-loss abort recovery. If foreground
     execution fails, is interrupted by `SIGINT`/`SIGTERM`, or loses its lease
     and did not reach a terminal or suspended snapshot while holding the
     lease, call `reconcilestore.run_abort`. Inside one immediate transaction
     while the exact live lease still owns the attempt, `run_abort` expires the
     lease strictly before `now`, runs `fence_orphan` (cancelling all
     descendants by `parent_session_id`/`root_session_id` and fanout waves,
     releasing claims and marking the attempt fenced), and atomically
     reconciles that fenced terminal attempt to `attempt.state = 'reconciled'`,
     `superseded_by_fence = new_fence` and `work_tasks.state = 'needsDecision'`
     (or `'failed'` when task policy disallows human decision), keeping
     `version`, `fence` and `payload_json` in sync. `task_run_darwin.odin`
     checks the return value of `run_abort` and emits any abort failure message
     to stderr instead of ignoring it, then exits 1 with no stdout receipt.
   * External orphan recovery. Keep `noko task reconcile --expired-leases`
     (`fence_orphan`) behavior intact for `verify:task-reconcile`. A task left
     `running` with a unique latest `terminal`/`fenced` attempt at
     `superseded_by_fence == task.fence`, no active lease and no pending
     cancellation is atomically reconciled by `decide --rerun` or
     `decide --reject` to `attempt.state = 'reconciled'` and `scheduled` or
     `failed` so it can be rerun via `task run`.
   * Normal settlement. Open one immediate transaction verifying the live
     lease, matching task fence, attempt state and pure typed settlement
     decision in `odin/taskcommand/run_decide.odin`. Persist canonical
     `outcome` including `gateResults` (`[]`) and projected `costs`, reconcile
     the attempt with `superseded_by_fence = new_fence`, release `work_leases`
     and `workflow_session_claims`, record outcome evidence and advance
     `work_tasks` version and fence to `succeeded`, `failed`, `needsDecision`
     or `waiting`. When `status == .Suspended`, `issue_handover` populates a
     top-level `id` matching `work_handovers.id` and a valid non-null
     `contract.guardPolicy` object (defaulting to `{}` when absent), seals the
     digest matching `reconcilestore.sealed` and persists the packet. If
     settlement is refused, roll back, emit `report failed` on stderr and exit
     1.
   * Only after confirmed settlement commit, write one newline-terminated JSON
     object to stdout with `taskId`, `attemptId`, `sessionId`, `status` and
     `taskState`, adding `handoverId` only when a durable handover packet was
     issued. Exit 0 for `completed` with no lease loss or execution error, exit
     5 for `suspended` with a durable handover packet, exit 3 for `failed` with
     `loopNotConverging` and exit 1 for cancellation, lease loss, signal
     interruption, execution error or any other failure.

## Proof and acceptance

Keep the pure decision, schema, typed preview, completion, guard, continuation
and run-decision logic inside `odin/taskcommand` (`decide.odin`, `schema.odin`,
`decimal.odin`, `record.odin`, `completion.odin`, `continuation.odin`,
`run_decide.odin`, `run_workflow.odin`) so replay imports neither SQLite nor
the Darwin host. Avoid Odin reserved words (`foreign`, `distinct`) and Quint
builtins (`head`, `next`) as identifiers. Keep handles private to their owners,
copy borrowed SQLite rows before advancing and defer release of owned buffers,
statements, signal handlers and run results. Use named variants and checked
counter conversions. Preserve package guards and both vendor pins.

Keep BOTH Lean proofs and their weakened negative controls in
`tests/task_command/check.py` with zero `sorry`, `admit`, `axiom` or
`native_decide`:

* `odin/taskcommand/proofs/TaskCommand.lean` covers `accept`, `reject`,
  `rerun`, `cancel` and `answer`:
  * For `accept`, `reject` and `rerun`, application occurs iff all decision
    guards hold and `version < maxCounter`, yielding the exact target state,
    single version increment, unchanged fence and rejection on reapplication.
  * For `cancel`, application occurs iff `version == expected` and
    `cancelPending == false`, setting `cancelPending = true`, preserving state,
    version and fence, and rejecting reapplication.
  * For `answer`, application occurs iff the task is `waiting`, the handover is
    verified and sealed, the question and schema checks pass and
    `version < maxCounter`, transitioning `waiting` to `scheduled`, advancing
    `version` once, preserving `fence`, setting reservation pending and
    rejecting reapplication.
  * Every refusal preserves the state projection and emits no write.
* `odin/taskcommand/proofs/TaskRun.lean` covers `run` admission, settlement,
  cancellation, abort and recovery:
  * Atomic preflight and start admission occur iff preflight succeeded, the task
    is `ready` or `scheduled` (strictly `scheduled` on rerun), version matches
    with both version and fence headroom (`version + 2 <= maxCounter` and
    `fence + 2 <= maxCounter`), no active attempt, lease, reservation or pending
    cancel blocks start, and any prior attempt is uniquely latest, reconciled,
    superseded at the current fence and authorized by a human full rerun with
    generation headroom. Admission advances version and fence by 1 into
    `running`, and a second start while running is refused with zero state
    change.
  * No premature settlement occurs. Settlement occurs iff the task is `running`,
    the lease is active, unexpired, unfenced, uncancelled and credential-bound,
    and the snapshot is terminal or suspended. A settled attempt cannot settle
    twice.
  * Abort and cancellation recovery transitions require live or fenced
    ownership, release the active lease and leave the task in a non-running
    recoverable or cancelled state so neither cancellation nor failure leaves a
    task stuck in `running`.

Keep BOTH Quint models, their replay binaries and their compiled mutant controls
in `tests/task_command/check.py`:

* `tests/task_command/TaskCommand.qnt` and `tests/task_command/replay/` with
  deterministic witnesses from init covering `accept`, `reject`, `rerun`,
  `cancel` and `answer` (including stale version, wrong fence, busy lease,
  pending reservation, missing evidence, invalid handover or schema, overflow
  and replay), replayed in `-o:none` and `-o:speed` against `decide.odin`, plus
  the fixed wrong-fence compiled mutant failing at its predicted step.
* `tests/task_command/TaskRun.qnt` and `tests/task_command/run_replay/` with
  deterministic witnesses from init covering preflight refusal, duplicate start,
  lease renewal/loss, settlement refusals, completion, suspension, loop
  nonconvergence, full rerun and abort/cancellation/recovery transitions,
  replayed in `-o:none` and `-o:speed` against `run_decide.odin`, plus the
  lease/fence compiled mutant failing at its predicted step.

Keep `verify:task-command-parity` in the existing `mise.toml` test aggregate
and preserve all other mise tasks and test declarations. Run all 13
`odin/taskcommand` unit tests and both `odin/taskreconcile/local` run-store
unit tests in checked (`-o:none`) and optimized (`-o:speed`) modes with
`ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, and exercise all 16 public process test
groups in `tests/task_command/process.py` against both built binaries under
private isolated build roots per AGENTS and generated files under `.raven`,
using synthetic offline fixtures only (no agents, providers, shell workflows,
live credentials or external services):

1. `check_grammar`, `check_reads`, `check_answers`, `check_decisions`,
   `check_competing` and `check_run` (including filtered `list` failing closed
   with `invalid task payload` on malformed/non-object `payload_json`,
   unregistered workflow refusal with `task is not runnable` and zero store
   writes, and `run --dry-run` failing closed on invalid typed fields).
2. `check_answer_schemas` (positive `--text`/`--option` against string, enum
   and union schemas, object-default rejection, exact decimal equality,
   non-integer bounds, array `type`, local `$ref`, combinators and unsupported
   keyword refusals).
3. `check_historical` (pinned Rust-shaped SQLite and handover fixture under
   `tests/task_command/historical/`, exercising reads, dry-run preview,
   continuation packet answer and tamper refusals, and `decide --accept` with
   completion, findings, acceptance criteria and budget/convergence/inactivity
   guard evidence).
4. `check_projection` (golden Rust `Task` payloads with `schedule`/`event`
   triggers, `director`, `guard.lease`, `guard.handover`,
   `workflowDefinitionDir`, `context`, `owner` and unknown stored members,
   asserting canonical field order with `plan` immediately after `instruction`,
   recursively sorted `temporaryWorkflow.definition` keys and untouched store
   files).
5. `check_execution`, `check_nested`, `check_handovers`, `check_loops`,
   `check_failures`, `check_interruptions` and `check_race` (real offline
   `noko/json-compose` and `noko/handover-request` execution, nested `caller`
   and `deep_caller` cross-workflow transitions, bounded loops and
   `loopNotConverging` exit 3, concurrent `task run` races, `SIGINT`/`SIGTERM`
   interruption, live cancellation settlement and post-failure /
   post-reconciliation orphan recovery via `decide --rerun` / `decide --reject`
   and `task run`).
6. Keep `tests/task_command/GAPS.md` accurate and honest for both revisions:
   report genuinely unimplemented or refused behaviors (unsupported node/plugin
   kinds, unported regex schema keywords `pattern`/`patternProperties`,
   non-local placement and run-time guard/gate evaluation, synthetic historical
   fixtures and proof boundaries) with no claim of full migration.

Verification owns the independent reconstruction, preflight, CLI/session and
process gates with complete logs and exit statuses; the complete release suite
follows independently including optimized tests and all Lean and Quint checks.
No checks have run in this design-revision step. Independent Neon review must
approve this revised design before implementation edits the remaining five
files.
