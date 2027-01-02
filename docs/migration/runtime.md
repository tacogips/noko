# Noko runtime migration and acceptance plan

This plan covers execution, storage, agent integration and serving. The historical paths below are relative to Noko commit `a5e62e1aa6e2420f1a24de437dcba95ebf516340`. Inspect a removed file with `git show a5e62e1:path`. Bare plan IDs and filenames refer to `impl-plans/active/`, design titles to `design-docs/specs/` and Odin paths to the current integration tree including `a1d47bb`. The Riela references are relative to `Sources/` at `627cecc50f3877a9713f8f1dfd81c9e1d657236b` in the sibling checkout. They describe useful behavior and failure cases. The new implementation owns its data format, ABI and CLI.

## What currently works and what it proves

* `odin/cmd/noko/main.odin` dispatches to local PDF inspection, AI, workflow inspection, an immutable GraphQL view and a local runner. The top-level discovery suffix mentions PDF alone. Check every installed command from the public executable and make its help discoverable as each capability lands.
* `odin/flowrun/design.md`, `plan.odin`, `machine.odin` and `host_darwin.odin` cover a finite invocation with at most two live effects and eight branch results. The runner uses ordered joins and fresh tickets. These are good local defaults. A process exit loses the scheduler, so even a fully green local replay says nothing about recovery across process boundaries.
* `odin/flowgraph` projects an inspection view. It can intentionally skip execution semantics. `odin/flowapi/design.md` serves a single file on loopback with a launcher-provided secret. Neither authorizes writes, executes the inspected view or supplies a multi-session control service.
* The adapter and CLI support constrained Claude and explicitly selected Codex turns through their Miko drivers. The Codex route remains an incomplete R4 increment; progress, deadline settlement and status coverage have open review findings.

Track each item below as **pending** until a separate integration test exercises it through a consumer. A reviewed model can be complete while its host is missing.

## Resolve contradictions before implementation

| Historical evidence | Odin decision |
| --- | --- |
| `impl-plans/HANDOVER.md` marks Phase 4B merged. `impl-plans/active/p4b-09-noko-runner-nested-fanout-e1.md` still says Ready. `crates/core/noko-runner/src/runner/execution.rs` includes cross-workflow, fanout and claimed-launch modules. | Reconstruct observable results and interrupted executions from the Rust call paths. Do not import the old plan statuses as completion evidence. |
| `design-docs/specs/design-config-db-workflows.md` and `impl-plans/active/d39-02-sqlite-workflows-schema.md` establish a database-owned catalog. `crates/core/noko-store-sqlite/src/workflows/schema.rs` has catalog authority and durable workflows. Today's Odin runner takes a file. | Retain file authoring and preview. Compile the exact bytes once. Persistent runs pin the registered revision. A one-off run uses an invocation-private catalog entry, inaccessible to other clients. No process-wide path overrides, live re-reading during a run or requirement to parse generation 15 databases. |
| `impl-plans/HANDOVER.md` mentions nine vendors. Decisions D33–35 and `design-muse-acp-and-unified-usage.md` extend the designs in `design-aiagents-acp.md`. The final `crates/ai-agents/noko-ai-agents/src/core/vendor.rs` has 14 variants. | Use the final route list below. A listed variant is an obligation to assess and test. Keep turns, usage, tool calls and typed decisions as separately declared capabilities. |
| `design-server-cli-bots-ask.md` describes Ask and pairing. `impl-plans/active/p6-server-http-graphql.md` explicitly withdraws standalone Ask, flat multi-bot CRUD, old pairing and remote-forwarding roots under D25. D38 combines the human-facing roles. | Expose one MainBot per instance with delegated work, knowledge and research. Keep authorization and task handoff. Verify unapproved legacy operations remain unavailable. |
| The same server plan leaves fenced writes open. `impl-plans/active/fr10-services-graphql-server-core.md` calls out claim revocation before a Git push. `crates/services/noko-server/src/workflow_ops.rs` contains both local apply and provisioned authority. | Every external writer must demonstrate current authority immediately before the effect and explicit recovery afterward. Treat ambiguous external outcomes as unresolved until reconciled. |

Apply the [cross-package recovery cases](recovery-cases.md) at each owning stage.

## Delivery sequence

### R1. Compile one executable definition

Use `crates/core/noko-workflow/src/{decode,instance,inherit,resolve,expr,inputfilter,step_policy,requirements,validate}.rs`, `p4a-02-noko-workflow.md` and `d39-08-cli-workflow-commands.md` under `impl-plans/active/`. Compare Riela's `RielaCore/DeterministicWorkflowRunner+InputFilters.swift` and `RielaCore/DynamicWorkflowPolicy.swift`.

1. Move execution validation out of the command host into a headless plan package shared by registration, preview, run and service entry. Maintain distinct node definitions and step uses. Resolve inheritance, instance parameters, placement, node payloads, role requirements, input projections and tagged transition targets into dense index arrays. Reject unsupported executable fields. Report exact field paths without exposing prompts or credentials.
2. Support authoring, import/export, validate, list/show, update, compare revisions and delete. Preserve the ability to express conditional decisions, failure policies, reusable nodes and bounded cycles. Use one canonical format. Provide a conversion front end only when needed for a real authoring workflow.
3. Test identical revision digests from CLI and service. Cover duplicate keys, aliases resolving to the same ID, malformed expressions, cyclic inheritance, mutually matching routes, inaccessible dependencies, unknown effects inside unreachable branches and overflow at every configured limit. Invalid input must cause zero launches and zero catalog writes.

### R2. Commit a revision, claim a run and recover it

Read `crates/core/noko-session/src/{claim,publication,inbox,contracts}.rs` and `crates/core/noko-store-sqlite/src/{tx,journal,root_recovery,attempt_proof,definition_history,manager_control,backend_events}.rs`. Plans include `p4b-02-noko-session-contracts.md`, `p4b-03-noko-store-sqlite-extensions.md`, `d39-10-cli-run-session-task-commands.md` and `d39-14-d39-e2e-regression-suite.md`. Riela separates session family and nested invocation persistence in `RielaCore/SQLiteWorkflowRuntimePersistenceStore+SessionFamily.swift` and `+NestedInvocations.swift`.

* Resolve a single configured database, artifact location and tool policy at startup. Encapsulate SQLite handles and transactions in one storage package. Pin external source dependencies as Git submodules. Keep runtime tables independent from the search index.
* Persist immutable definition revisions, sessions, claims, attempts, parent-child links, ordered events, receipts and effect intents. Use a single writer per host plus database uniqueness and conditional updates across processes. A claim contains the run, monotonically increasing generation and owner. A transition must atomically check the claim and expected sequence and append its event, update the projection and record any new effect intent. Never hold a write transaction across a provider call.
* Record stable operation IDs and distinguish unissued, issued, confirmed and uncertain effects. On restart, recover a confirmed receipt without repeating its effect. Query an idempotent endpoint by operation ID when possible. Otherwise pause and surface the unresolved action for operator reconciliation. A local commit cannot guarantee exactly-once delivery to another system.
* Implement start, continue, suspend, stop, resume, rerun from a chosen point, session family inspection, diff, event history and root result export. Resume continues the pinned revision. A rerun starts a fresh lineage with explicit carryover. Compare `RielaCore/DeterministicWorkflowRunner+Recovery.swift` and `+RerunCarryover.swift`.
* Acceptance requires two competing processes, a stale generation after takeover, crash injection on either side of launch and receipt commits, lost database access, disk full, failed commit and recovery after reopening. Assert a single winning claim, no stale publication, no duplicate terminal result and clear unknown-outcome reporting.

### R3. Extend the running coordinator

Use `crates/core/noko-runner/src/runner/execution/{claimed_launch,cross_workflow,local_fanout_rounds,local_fanout_settlement,git_attempt}.rs`, `crates/core/noko-loop/src/{convergence,budget,gate_visit}.rs` and `crates/core/noko-runner/src/stall/{decision,progress,handover,replacement,watchdog}.rs`. Compare `RielaCore/DeterministicWorkflowRunner+Fanout.swift`, `+NestedReservations.swift`, `+StepSupervisor.swift` and `RielaCore/LoopConvergenceTracker.swift`. Follow the behavioral cases in `p4b-08-noko-runner-core-watchdog.md`, `p4b-09-noko-runner-nested-fanout-e1.md` and `design-docs/specs/design-node-stall-recovery.md`.

* Publish the parent reservation before nested calls, dynamic workflows, fanout or cross-workflow dispatch. Recover by reservation and child ID. Store branch indices, stable output references and a cursor. Bound concurrent slots separately from total items. Refill workers as capacity opens while preserving deterministic join order. Charge nested work and retries to the root budget. Handle empty input, failure, cancellation and drained children.
* Add review gates, convergence detection, timeout, retry delays and D18 recovery. Separate progress evidence from heartbeat traffic. Charge nudges, retries, replacement and handover restarts. Require an authenticated, matching attempt before progress resets a timer. Reject a second transition match. Park suspended work without occupying a worker thread.
* Add Git finalization with pinned workspace identity, recorded predecessor and conditional ref updates. Check claim validity immediately before publication. Reconcile the actual ref after an interrupted push. Test against local temporary repositories only.
* Replay empty and skewed fanout, out-of-order completion, restarted join, duplicate result, cancellation racing success, no progress despite heartbeat, exhausted budget, failed handover and revoked publication. In a stopped family no child may publish a successful continuation.

#### Recovery checks from the Riela execution diagrams

Use the pinned design-docs/assets/riela-workflow-internals.svg to trace
a single invocation from CLI, event, service and child call. Feed all four
through the same admission rule. Record input consumption, the accepted
result, the outgoing publication intent and the next cursor in one local
commit. Deliver from the outbox after commit. Kill the process before the
commit, after it and after delivery before acknowledgement. Check that
one receipt advances the cursor once. A receiver without deduplication
requires an explicit unknown outcome after ambiguous delivery.

Use riela-loop-engineering-comparison.svg to separate child ownership from
gate repetition. Run a two-branch child, fail one review, request a repair
and resume the parent only after a passing re-review. Reject missing gate
evidence. Resume keeps the session and attempt history. An explicit rerun
creates a linked child with independent receipts. Inject a delayed success
from the old branch and check that it cannot complete the new one. Inspect
both failures and accepted results after reopening the run.

### R4. Expand Miko routes independently of durable scheduling

Start alongside R1. Use `crates/ai-agents/noko-ai-agents/src/{core/vendor.rs,driver/,routing/,utilities/usage/}`, `crates/services/noko-adapter/src/{agent_routes,permission,worker_exec,stdio_framing}.rs`, `p6-acp-agents-typed-providers.md` and `muse-03-aiagents-muse-acp.md` through `muse-07-formal-policy-vectors.md`. Riela's `RielaAdapters/AgentGatewayACPV2Turn.swift` projects stream updates and the terminal stop reason. `RielaAdapters/GatewayTurnLifetime.swift` owns a bounded turn lifetime. Keep these duties in Miko.

| Increment | Historical workload | Acceptance before exposing it |
| --- | --- | --- |
| Local providers | Claude Code, Codex, Cursor, Antigravity | First connect the existing Codex driver through Noko. Select model, preserve working-directory policy, stream progress, collect structured output, cancel and join. Reject an unsupported route before process creation. |
| Protocol adapters | Cursor ACP, Kiro ACP, OpenCode ACP, Muse ACP, Pi RPC | Negotiate capabilities and session reuse. Keep Pi on its native RPC. Exercise fragmented frames, unexpected tool requests, permissions, partial writes, late responses and missing terminal evidence. |
| Network providers | Cursor API, OpenAI, Anthropic, Gemini, OpenRouter | Use the pinned HTTP client with explicit endpoint policy, deadlines and cancellation. Verify streaming, usage, structured decisions, partial responses and rate limiting against local fixtures. Preserve the typed decision choice including TypeSafe and OpenRouter. |
| Usage providers | Claude, Codex, Gemini, Antigravity, Kiro, Muse | Recheck `utilities/usage/mod.rs` and `runner.rs` per provider. Represent unsupported, expired and unavailable separately from zero use. Test absent resets, overlapping windows and per-source freshness. Share measurement semantics with AI Usage Gauge without importing its UI. |

The host accepts a user-authorized provider policy and intersects it with the node request, launcher capability and workspace permissions. Select a single eligible driver before acquiring execution rights. Do not switch vendors after an ambiguous dispatch. Keep tokens out of command arguments, diagnostics, replay inputs and session snapshots. Test capability denial before side effects, revoked access during a turn and teardown with a slow child. Distinguish offline protocol evidence from a live provider test.

Run `mise run test:codex-route` for the offline Codex selection proof, model,
replay mutation controls, checked and optimized native tests, and synthetic
app-server CLI fixture. This is offline evidence, not a live provider test;
the remaining R4 routes and capabilities are still pending.

Run `mise run verify:protocol-routes` for the local Pi RPC, Cursor ACP, Kiro
ACP, OpenCode ACP and Muse ACP turns of the same `noko ai run` operation
(`impl-plans/noko-protocols/operations.md` states scope and limits). It covers
package boundaries, a Lean proof of admission and dispatch, Quint replay through
the production Odin decisions with tamper controls, an external adapter consumer
and the real debug and speed CLIs against private synthetic launchers. It is
offline evidence only: no provider, credential, account, network service or real
launcher is involved, and live use needs a separate spend approval and
confinement policy that this route does not provide.

The local `noko ai run --usage` route reports the final selected usage snapshot
on stderr before attempting the answer. Usage reporting is opt-in; existing Codex progress and terminal status remain independent of that flag. Absent fields are
shown as unknown, independently of fields explicitly reported as zero. The
usage-route task covers offline CLI snapshots, settlement and IO unit tests and
production decision replay. `tests/usage_route/replay/check.py` exports the
directed Quint witnesses and 100 traces from seed 5162887, and replays them
through `tests/usage_route/replay_runner` with the real aicli decisions in the
debug and speed builds. It corrupts each expected field in both groups, corrupts
each directed witness alone, requires the first diagnostic to name that step and
field, and checks that the pristine file is unchanged and still replays. It also
rejects a seed that differs between the task body and the CLI controls. The CLI
golden controls use the same seed to order field, value and adjacent-order
mutations. Acceptance stays open until the proof node records a passing
`test:usage-route` run with its log.

### R5. Work, memory and delivery

Depends on R2. The work and recovery cases come from `p4a-03-noko-memory.md`, `p5-03-noko-work.md`, `p5-04-noko-retention.md`, `p5-05-noko-dirtxn.md` and `design-docs/specs/design-work-pkg-registry.md`.

* Provide versioned memory, scoped key/value updates, cache invalidation, snapshots, history comparison and retention. Inspect `crates/core/noko-memory/src/{digest,kvstore,write_intent,gc}.rs`. Publish immutable blobs before references. Keep in-progress output, pinned revisions and all referenced artifacts safe from garbage collection. Rebuild Hako indexes from committed data with a watermark. Test interrupted publication, duplicate delivery, stale index reads and collection during an active run.
* Model boards, tasks, dependency trees, comments, links, reviews, handover, workspace placement and deliverables using `crates/services/noko-tasks/src/{board,tree,comments,autonomous_review}.rs` and `crates/core/noko-work/src/{guard_coordinator,dispatch,deliverables}.rs`. Preserve the chain from task to attempt to immutable evidence. Verify a failed review returns to the responsible worker and a superseded attempt cannot close the task.
* Add hooks, schedules, source cursors, overlap policy, deduplication and durable outbound delivery using `crates/services/noko-events/src/{cursors,dedupe,receipts,replay,supervise}.rs` and `crates/core/noko-specialist/src/{lease,monitor,delivery,transport_store}.rs`. Verify crash and replay before and after acknowledgment. Keep delivery receipts separate from run completion. Scope MainBot supervision, drone handoff and restart to the serving instance as in decisions D26–27 and D38.

### R6. Expose the same operations through a bounded service

Depends on R1–R3 for workflow changes and R5 for work mutations. Develop read-only queries earlier. Compare `crates/services/noko-graphql/src/{schema,authorization,preflight,execution,loop_views,session_views}.rs`, `crates/services/noko-server/src/{listener,serving_admission,passkey_http,workflow_ops}.rs`, `RielaGraphQL/GraphQLWorkflowExecutionValidation.swift` and `RielaServer/RielaAPIScopePolicy.swift`.

1. Keep transport, parsing and schema mechanics in the pinned libraries. Compile the selected operation and resolve fragments, aliases, parameter types and size bounds before calling application code. Check each requested root against the authenticated principal, exposed profile and resource owner. Reject the entire operation before any writes when one selection is unauthorized.
2. Add catalog, revision, model/provider inventory, task, run, session, loop and diagnostic views. Page by committed event sequence. Provide start, resume, rerun, stop, continue, handoff and manager control through the same use cases as the CLI. Bound request bodies, concurrent clients, queue depth, output bytes and shutdown time. Version server admission so a retired instance cannot acknowledge new work.
3. Cover generation-controlled local admission for a trusted parent with `noko workflow serve --generation G --runtime N --store ROOT`. The pure `odin/servingadmission` package holds the lease, count and retirement decisions of `serving_admission.rs`. The Darwin host binds a loopback listener on private pipes, revokes the generation on control end of input and drains within fixed bounds. Its design, bounds and acceptance gate `verify:service-generation` are in [noko-service-generation.md](noko-service-generation.md). The `--once` and `--runtime` modes are unchanged.
4. Cover key lifecycle, passkeys, redacted telemetry, authenticated hooks, console assets and plugin ingress. Test revocation, expired credentials, a mixed-authorization request, stale generation during reload, malformed framing, cancellation of an active response, a slow reader and deterministic shutdown. Run a real loopback client against a fresh executable and database and compare reopened state through the CLI. Do not equate a static GraphQL read with control-plane coverage.

### R7. Distributed and isolated execution

After durable local execution, add bounded remote placement. Consult `design-docs/specs/design-distributed-tailcat-p2p.md`, `impl-plans/active/{p4b-06-noko-distributed,p6-sandbox-publicweb}.md`, `crates/core/noko-distributed/src/{controller,dispatch,fence,stop_proof,artifact}.rs`, `RielaCore/DistributedJobController.swift` and `RielaServer/DistributedWorkerLoop.swift`.

* Bind a dispatch to the selected worker, policy, generation, immutable inputs, resource budget and deadline. Validate the sandbox or explicitly authorized native path for each launch. Keep per-node container choice, registered defaults and plugin permissions. No silent host fallback. Offload artifact bytes through a confined local store or Soko by digest while keeping the authoritative receipt local.
* Use an epoch and durable outbox for results, cancellation, escalation and answers. Progress can be lossy. Keep handoffs as typed artifacts or state updates. Reconnect after a partition with bounded replay. Require a terminal receipt or a verified stop before a replacement can repeat a non-idempotent action.
* Exercise two isolated local workers, a duplicate assignment, old-epoch traffic, interrupted transfer, corrupted digest, lost acknowledgment, concurrent cancellation, worker death and a controller restart. Verify publication authority and charges per attempt and convergence after rejoin.

## Package ownership and workflow gates

The proposed split follows consumers. A headless plan compiler and scheduler must replay without linking SQLite, Miko providers, sockets or a UI. Storage owns the database, migrations and durable byte copies. Miko owns provider processes and protocol buffers. A host composes these with small procedures and opaque contexts whose lifetime ends only after cancellation and join. The command and service borrow request bytes for parsing. A run owns immutable plan arrays and a bounded slot pool. Each slot retains its result until publication or explicit discard. Release per-attempt arenas only after all producers finish. Keep native handles private. Enforce the dependency graph with `mise run verify:packages` and explicit transitive exclusions for each new replay entry.

Run each increment through Riela design, independent design and proof review, implementation, independent tests, command verification and independent implementation review. A rejected design returns to design. A failed proof requires a reviewed correction and renewed approval when inputs change. A failed implementation or review returns to implementation with the exact failing evidence. A successful increment advances the queue to the next dependency-ready item. An exhausted attempt limit records an unresolved item and diagnostic, never completion.

Each gate needs fresh evidence bound to the exact source and dependency revisions. Prove arithmetic bounds, authority comparisons and ordering with Lean. Model interleavings, cancellation, restarts and crash boundaries in Quint with the Rust simulator. Replay named paths and seeded traces through production Odin decisions, including invalid transitions. Require the original to pass before accepting any negative control, check the targeted failure and restore the original for a passing rerun. Test both checked and optimized builds with allocator tracking, offline fixtures and a real CLI or server consumer. Run `mise run test` on the integrated revision. Record unresolved production assumptions, test coverage and the next dependent item before advancing.
