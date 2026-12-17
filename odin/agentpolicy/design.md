# R4 agent policy and single-turn consumer

Design for review on Darwin. The deliverable for implementation is an importable
Noko worker operation under this directory. Existing commands, workflow dialects,
gates and pinned Miko stay unchanged. No service, store, live provider, credential
source or network is needed to exercise it.

## Invariants to review

1. Dispatch implies exactly one explicit, implemented route and a matching live
   grant for the entire request, launcher and workspace. Selection cannot acquire
   execution rights. Adding authority to one input cannot compensate for a missing
   right in another. Admission denial produces zero opens, prompts, progress and charges.
2. For one issued attempt, at most one reservation, one invocation of Miko and
   one prompt are possible. Reservation precedes every user callback. No failure,
   ambiguous delivery, retry hint or loss of authority restores the right.
3. Only the current owner may advance the run. An accepted stop prevents further
   progress and publication. Physical cleanup still runs. The first settlement
   freezes cause, evidence, accounting and output. Stale operations are inert.
4. Publication implies one successful turn with explicit positive stop evidence,
   valid complete output, clean close and continued authority at commit. An ACK,
   stream, usage, process exit or valid JSON alone proves none of this.
5. Charge a dispatch once. Account a final measurement at most once. Unknown,
   absent, stale and measured zero are distinct. No arithmetic wraps and no
   partial update escapes a rejected operation.

## Inventory and boundaries

Use the local reference snapshot. The final Rust noko-ai-agents/src/core/vendor.rs
and driver directories supersede earlier counts in design-docs/specs/design-aiagents-acp.md
and impl-plans. Use agent.Vendor, vendor_valid, vendor_all, vendor_info and
parse_vendor directly. Require an explicit canonical ID at the request boundary
(the zero enum is Claude). Reject aliases, case folding and unknown values.
The following table is an independent test oracle. Gateway names refer to
Sources/RielaAdapters/AgentGatewayNodeAdapter.swift gatewayVendor. A dash means
no distinct mapping there. Sources identify eligible supplied subscription
observations per utilities/usage/{mod,runner,claude,codex,kiro,muse,gemini}.rs.
No subscription fetch is implemented.

| Rust variant and Miko ID | Reference transport | Riela gateway selection | Noko turn | Subscription sources |
|---|---|---|---|---|
| ClaudeCode → claude-code | local CLI | claudeCodeAgent | text | CLI stdio, OAuth |
| Codex → codex | local app-server | codexAgent | text, approved object | CLI stdio, OAuth, session fallback |
| Cursor → cursor | local CLI | cursorCliAgent → cursor | blocked | — |
| CursorAcp → cursor-acp | external ACP | — | blocked | — |
| KiroAcp → kiro-acp | external ACP | — | blocked | CLI text |
| OpenCodeAcp → opencode-acp | external ACP | — | blocked | — |
| MuseAcp → muse-acp | external ACP | museAgent → muse | blocked | CLI JSON |
| PiRpc → pi-rpc | native RPC | — | blocked | — |
| Antigravity → antigravity | local CLI | antigravityAgent | blocked | CLI JSON |
| CursorApi → cursor-api | HTTP | officialCursorSDK | blocked | — |
| OpenAi → openai | HTTP | officialOpenAISDK | blocked | — |
| Anthropic → anthropic | HTTP | officialAnthropicSDK | blocked | — |
| Gemini → gemini | HTTP | officialGeminiSDK | blocked | CLI JSON |
| OpenRouter → openrouter | HTTP | officialOpenAISDK with openRouter | blocked | — |

* Rust services/noko-adapter/src/agent_routes.rs maps CursorCliAgent to
  CursorAcp and Cursor to CursorSdk. Neither mapping permits substitution.
  Keep all three Cursor identities separate, as well as Claude vs Anthropic,
  Gemini vs Antigravity and OpenAI vs OpenRouter. Rust routing/provider.rs
  and routing/mcp.rs are configuration boundaries. Never infer a route from
  model syntax, provider settings, default executable, availability or key.
* Both enabled routes support explicit model selection, fresh turns, progress,
  cancellation and optional reported turn usage. No route permits tools,
  permission grants, MCP, reuse, steering, model listing, transcription,
  subscription IO or typed decision execution. Catalog MCP flags on Claude
  and Codex, model listing on HTTP vendors, transcription on OpenAI, Gemini
  and OpenRouter and the six usage flags are historical capabilities.
  Keep them visible separately from executable rights.
* Preserve Decision_Provider { Unspecified, TypeSafe, OpenRouter } independently
  of Vendor. TypeSafe/Jev is a typed evaluator outside the 14. A decision
  request requires a named choice and returns Unsupported_Decision with that
  choice intact, even for an otherwise enabled turn. Never downgrade to JSON
  prompting. Future support requires exact named answers and kinds, scores,
  confidence and distributions with caller-owned thresholds. The approved
  object below is structured turn output only.
* Per p6-acp-agents-typed-providers and muse-03 through muse-07, adding a
  catalog entry cannot enable a driver. Require separate review, fixture
  vectors and production binding. ACP needs negotiation, scoped reuse and
  permission replies, Pi its own RPC. Test fragmented frames, partial writes,
  late replies and absent terminal status. HTTP requires pinned transport,
  explicit endpoint and secret policy, stream, cancellation, partial response,
  rate limit and decision fixtures. No probing, helper commands, session
  scanning, OAuth refresh, keychain, status files or account discovery here.
* RielaAdapters AgentGatewayACPV2Turn distinguishes accepted, updates and
  finished. GatewayTurnExecutor.finish in GatewayTurnLifetime requires retaining
  execution through shutdown even on disconnect. GatewayPermissionDelegate,
  AgentGatewayMCPServers and Rust permission.rs, worker_exec.rs and
  stdio_framing.rs describe distinct permission, confinement and framing
  responsibilities. No generic stdio worker, sandbox claim, interactive
  permission reply or tool execution here. Miko alone handles protocol
  correlation, denial replies, redaction, retries, process groups and reap.

## Interfaces and ownership

Keep pure policy, lifecycle and accounting in odin/agentpolicy, importing
base/core and vendor/miko/agent only. A separate odin/agentpolicy/worker
imports its parent, agent, codex, claude and wire. This production consumer
owns the synchronous call and output validation. Replay imports only the
parent. No import from cmd, flowrun, SQLite, network, UI or reference trees.
The existing odin/adapter.Route is Claude-only and rejects output schemas.
Leave that path intact. Do not impersonate Claude to run Codex, copy adapter
machinery or implement a second Miko session. Use private helpers and one
closed driver switch inside worker. No public driver override or unchecked
execution of a caller-built plan. Names below describe Odin signatures.

* capabilities(id: string) → (Capabilities, Reason) returns vendor, transport
  family, supported operation bits, output modes and source mask. Unknown
  differs from known but unimplemented. Zero masks grant nothing.
* Attempt = (run, generation, owner, execution, step, node), all nonzero u64
  host IDs, compared fieldwise. Request contains Attempt, vendor ID, model,
  prompt, workspace ID, Operation, Output, Decision_Provider, agent.Tool_Policy,
  explicit Deny_All permission and requested feature bits. Operation is Turn,
  Subscription_Fetch or Decision. Output is Text or Approved for Turn only.
  Use invalid zero tags except where explicitly meaningful. No catch-all
  options. Reject unknown enum ordinals, extra bits and irrelevant fields.
  A decoder must reject duplicate, unknown or discarded options before
  constructing this value. There is no authored Session_Config.
* Host Policy contains explicit consent, Attempt, nonzero policy revision,
  exact authorized Request including prompt bytes, launcher ID, workspace ID,
  allowed operations and outputs, and limit ceilings. Launcher contains
  nonzero ID and revision, exact vendor ID, model, executable, supported
  operations and outputs, trusted restricted profile assertion and ceilings.
  Workspace contains nonzero ID and revision, bound launcher ID, cwd, HOME,
  optional CODEX_HOME, explicit isolated, allow_launch and allow_read flags,
  operations, outputs and ceilings. Policy pins both revisions and exact paths.
  Each authority comes from trusted host storage distinct from node data.
  The host guarantees unique immutable ID/revision bindings and supplies
  private, fresh, symlink-free directories with no project hooks or credentials.
  An arbitrary executable cannot be confined by lexical checks.
* Limits = (deadline_ms, stream_bytes, result_bytes: u64, events: u32).
  resolve(request, policy, launcher, workspace, limits) → (Route, Reason)
  is total, pure and allocation free. Route borrows immutable inputs, names
  the single vendor, output, effective limits and full binding. It conveys
  no right. Require the requested bits in every mask and bounds within every
  ceiling. Reject excess, never silently clamp or strip. Even explicit
  launcher support cannot enable a blocked transport.
* issue(route, host_serial: u64) → (Grant, Reason) is the trusted issuer
  operation after resolution. Require a fresh nonzero serial. Bind the full
  route and serial, initially Fresh. The issuer owns one stable Grant by
  pointer, never copies or reissues it, and serializes access. This is an
  in-process authority boundary, with no protection against a malicious
  embedding program. No global registry. Invalid zero grant is inert.
* worker.execute(request, policy, launcher, workspace, limits, grant: ^Grant,
  control: ^Control, progress: Progress_Sink, a: mem.Allocator) → Outcome.
  Recompute resolve and compare the complete binding including limits and
  serial against Control's expected serial and attempt. A nonmatching call
  cannot consume the real owner's grant. Reserve by changing Fresh to Held
  before reading time, polling or emitting. Every reserved exit spends it,
  including prelaunch stop and allocation failure. Reentry sees Duplicate.
  Control has stable identity, atomic sticky revoked and cancelled flags
  and a monotonic millisecond clock (production core:time, deterministic
  test seam). Host sets revoked on any claim, policy, launcher or workspace
  withdrawal. Only flag stores may race with the single owner.
* Outcome contains a fixed Receipt and owned text or a present boolean
  (false is a valid Approved answer). worker.release(^Outcome, a) frees
  the transferred text once and zeroes the value, safe on zero. Borrow
  immutable inputs through release of the grant and run, whichever is later.
  Keep options, config, env arrays, callbacks, clock and cancel storage
  stable through return. Callbacks are synchronous, bounded, nonblocking
  and cannot retain views. No lock across Miko, sink or cleanup. No
  background work. Use defer for every acquisition, including rejected
  outcomes. Do not retain pointers into movable return values.

## Admission order and limits

First failure wins within this sequence. Return fixed Reason values, no
echoed details. Pure resolve starts at step 2.

1. Missing grant/control → Missing_Authority, nonfresh → Duplicate, wrong
   owner/attempt/serial → Stale. No callbacks or mutation.
2. Invalid identity, tags, feature bits, absent required fields or invalid
   operation/decision pairing → Invalid_Request. Only Turn requires model,
   prompt, permission and output. Only Decision carries a decision provider.
   All operations require Attempt, workspace and vendor. Invalid ID → Unknown_Vendor.
   Decision → Unsupported_Decision. Fetch → Unsupported_Fetch. Blocked turn
   → Unsupported_Transport. Unsupported output, tools other than NoTools,
   permission other than Deny_All or any requested extension → Unsupported_Feature.
   Include images, effort, web, shell, system prompt, environment, arguments,
   endpoint, auth, tools, persistence, reuse and retry overrides in denials.
3. Missing consent, mismatch of request, revisions, vendor, model, masks,
   profile, permissions or workspace → Denied. Invalid paths, text or limits
   → Invalid_Input. Mismatch against issued binding → Stale. No fallback.
   For equality compare lengths first and reject oversized equal-length
   inputs as Invalid_Input before content comparison.

The following bounds apply at step 3.

* Require strict UTF-8 without NUL. Prompt 1..65536 bytes, nonblank after
   Unicode space trimming, passed verbatim. Model matches ASCII
   [A-Za-z0-9][A-Za-z0-9._:-]{0,127}. Each path 1..1023 bytes, absolute,
   nonroot, no empty, dot or dot-dot components or trailing slash. HOME
   strictly below cwd on a component boundary. Codex also needs a disjoint
   CODEX_HOME strictly below cwd. Claude forbids CODEX_HOME. No stat or
   resolution. Check lengths before scanning or comparing unbounded data.
* Positive maxima are 300000 ms, 1048576 cumulative progress text bytes,
   65536 final bytes and 4096 events. Require result cap ≤ stream cap.
   Check ceilings themselves against maxima. Use n ≤ cap − used after
   used ≤ cap, before adding or narrowing. One call owns one turn, one
   child at most and constant policy storage. No retained stream history.
   Host bounds concurrent calls, with one independent control per attempt.

## Run and settlement

Use public pure transitions shared with replay. begin(^Grant, binding) creates
a Held run, dispatch(^Run, ticket) changes Held to Running and charges one,
observe(^Run, ticket, event_kind, byte_count) accepts progress only in Running,
stop(^Run, ticket, cause) latches the first cause into Stopping, and
finish(^Run, ^Grant, ticket, facts) settles Stopping after any required
drain or Running after return. Ticket is full Attempt plus grant serial.
Reject mismatches before inspecting payload. Only the owner supplies facts.
A stopped prelaunch run has no driver and zero charge. After dispatch require
return from the synchronous call before finish. Grant becomes Spent and run
Done together. Repeated dispatch, late events, second finish, and every
operation on Done leave all fields unchanged. No side effect arises from
replaying the pure dispatch transition.

Sample revoked, cancelled, then timeout in that priority after reservation,
immediately before dispatch, from agent.Cancel.requested, before each
progress callback, after return and just before settlement. The final
sample linearizes publication. Once stopped, cancellation always reads true.
Start once at reservation. Regression against last tick or now − start ≥
deadline expires the run, checking order before subtraction. No renewed
budget for startup, prompt or validation. Pass positive remaining time plus
1000 ms as a driver backstop for startup_ms and turn_ms or timeout_ms.
The shared cancel check remains authoritative. Use 500 ms Codex settle,
500 ms grace and 2000 ms reap. Driver polling and OS cleanup may outlast
the deadline. A cleanup failure is evidence of uncertainty about resources,
never a guarantee that a child is gone.

After dispatch call agent.run_turn exactly once with agent.AGENT_PROTOCOL_VERSION,
retry.max_attempts = 1 (default_config otherwise allows two), exact model,
cwd and executable, NoTools, permissions None, no extras or overrides.
Use only explicit HOME and CODEX_HOME for codex.driver with trusted_profile
from the approved launcher, nil spawn hook. For claude.driver use only HOME
and fixed PATH=/usr/bin:/bin with absolute executable. Both use 1 MiB frame
and 8 MiB cumulative stdout caps via max_frame_bytes and max_session_bytes
or max_turn_bytes. Prompt worst-case JSON expansion fits one request.
Miko owns internal buffering, startup rollback and close. Do not call open,
prompt, interrupt or close separately.

Use agent.Event_Sink to count each delivered event and its text bytes before
forwarding. These limits cover Miko deliveries, including replacements,
independently of wire caps. PermissionDenied latches Permission_Denied and
returns false. Invalid kind then exceeded cap latch Protocol or Limit
respectively. Forward only ticket, ordinal, kind and byte count to optional
progress(ctx, record) → bool. No text, thinking, warnings or numeric usage
in logs. A false return latches Sink_Closed. Poll again after the callback.
Never rely on Miko's generic Cancelled to recover the original stop cause.

Receipt records ticket, selected vendor, charge, progress counts, attempts,
primary and close agent.Error_Kind, driver unknown_outcome, cleanup_failed,
stop class, validation bits, final Reason and accounting presence. No error
message, arbitrary code, session ID, prompt, raw output, secret, environment
or path. Keep evidence independent even on failure. Preserve Miko's reported
uncertainty and conservatively flag unresolved dispatch when a charged call
lacks definitive completion. No automatic retry even if retryable. Classify
after drain. The first matching row determines the verdict, independent of
when the worker collected each fact. Always take the final control sample.

| Priority | Condition | Verdict |
|---|---|---|
| 1 | Earlier latched stop | Stopped with original cause |
| 2 | Final sample requests stop | Stopped with sampled cause |
| 3 | Invalid attempt count as defined below | Contract_Violation |
| 4 | Non-None primary error | Mapped primary verdict |
| 5 | Non-None close error | Cleanup_Failed |
| 6 | Stop class other than End_Turn | Mapped terminal verdict |
| 7 | `result_out_of_memory` | Out_Of_Memory |
| 8 | Invalid output | Invalid_Result |
| 9 | Invalid usage | Invalid_Usage |
| 10 | Otherwise | Ok |

The worker sets `result_out_of_memory` on Approved JSON parse Memory or
any Out_Of_Memory observed by the allocation probe around the turn and
validation, including Text mode. Keep this fact independent of output and
usage validity. A primary OutOfMemory still matches row 4. Skip fallible
parsing after a known stop, driver or cleanup failure, invalid attempt
count, non-End_Turn class or prior probe failure. Preserve both driver
errors even when a stop wins.

Collect and commit the evidence as follows.

1. Contract violation (impossible attempts > 1 or error-free return without
   exactly one attempt), then primary error. Map OutOfMemory, Cancelled,
   EmptyResponse, Protocol, Process and Transport distinctly. Other non-None
   kinds give Driver_Failed with exact kind retained. Close error separately
   blocks success as Cleanup_Failed if no earlier cause.
2. Require exact end_turn. Classify absent or unknown as Unverified,
   max_tokens as Truncated, refusal as Refused and tool_use as Tool_Stop.
   No inference from text. Trust Codex's matched completed notification
   and Claude's verified result as translated by the pinned drivers.
3. Check length, UTF-8, NUL and nonblank final text. Use Miko's result,
   including its snapshot replacement and final usage precedence. For
   Approved pass exactly this fixed output_schema_json to Codex.

       {"type":"object","properties":{"approved":{"type":"boolean"}},"required":["approved"],"additionalProperties":false}

   Parse the entire response with wire.json_parse in a temporary wiping
   arena. Require exactly one decoded key approved and a Bool. Reject
   duplicate escaped names, extra fields, envelopes, fences, junk or
   mismatch as Invalid_Result. Map Memory to Out_Of_Memory. Never expose
   unchecked JSON. Text mode leaves schema empty.
4. Validate accounting. Stage the verdict and output locally. Perform the
   final control sample before finish even on failure. A sampled stop wins
   over a staged verdict, never over an earlier latched stop. On success
   only, move result_text out of
   agent.Outcome for Text and clear its source, or copy the boolean for
   Approved. Always agent.free_outcome with the originating allocator.
   Failure publishes neither output nor committed usage. No further fallible
   operation after committing. A caller losing authority after return must
   still fence publication in its own store.

## Accounting without IO

Use agent.Usage by value. Preserve its presence bits and reported values,
zero unused storage, reject unknown bits and nonfinite or negative present
cost as Invalid_Usage. No invented totals, subtraction of cache hits, cost
estimation or summing stream snapshots. A successful receipt contains one
final sample if any field is present. A failed turn's absent sample says
nothing about provider billing. Dispatch charge measures local invocation,
independent of usage or provider acceptance.

Expose assess(vendor, source, snapshot, now_s, ttl_s) → Assessment separately.
All times are unsigned UTC seconds. Use a bounded value snapshot per explicit
vendor/source pair with captured_s, status, optional credits (USD or credits,
presence per used, limit, balance and unlimited), and up to eight windows.
Each window has kind (Five_Hour, Weekly, Billing_Cycle, Other), positive
duration_s, utilization in 0..10000 basis points, hit flag and optional
reset_s. Five_Hour and Weekly require 18000 and 604800 seconds respectively.
Preserve each window in input order, including overlaps. Never infer resets
from duration or merge sources. Reject nonfinite or negative amounts, wrong
pair, invalid tags, zero TTL, future capture, overflow counts and inconsistent
fixed durations as Invalid_Usage before publishing any assessment.

Validate vendor, source tags and positive TTL first. For a known vendor
without that source return Unsupported. For an eligible pair without a
sample return Unavailable. Validate the entire supplied sample before
interpreting status. When `has_credits` is false ignore the credit storage.
When true require a valid unit and only known presence bits. Validate
amounts only for present fields. An empty `credits.present = {}` is valid
but unmeasured. A nonempty mask counts as a measurement even for a zero
balance or an explicit false Unlimited flag.

Preserve explicit Unauthorized, Token_Expired, Unavailable and Stale
separately. For Available or Limit_Hit, age ≥ ttl_s gives Expired.
All returns before the fresh table carry only status, with other fields
zeroed. Only subtract captured_s from now_s after rejecting future capture.

For fresh samples (age < ttl_s) retain the credit object, including its
unit and empty mask if supplied, and zero absent fields. Retain all windows
in order. Mark a window elapsed exactly when it has a reset ≤ now_s.
Ignore elapsed windows in the minimum. A missing reset leaves the window
active and its unused reset_s zero. Each active window contributes zero
if hit, otherwise 10000 − utilization_bps. Let m be the minimum only
when at least one window is active.

| Source status | Windows | Measured credits | Assessment_Status | has_remaining | remaining_bps |
|---|---|---|---|---|---|
| Limit_Hit | Any active | Either | Limit_Hit | true | 0 |
| Limit_Hit | None or all elapsed | Yes | Limit_Hit | true | 0 |
| Limit_Hit | None | No | Limit_Hit | true | 0 |
| Limit_Hit | All elapsed | No | Limit_Hit | true | 0 |
| Available | Any active, m = 0 | Either | Limit_Hit | true | 0 |
| Available | Any active, m > 0 | Either | Available | true | m |
| Available | None or all elapsed | Yes | Available | false | 0 |
| Available | None | No | Unavailable | false | 0 |
| Available | All elapsed | No | Expired | false | 0 |

A fresh explicit Limit_Hit is itself evidence of zero remaining capacity.
Credits alone never yield a percentage. For Available, either an active
hit or utilization_bps = 10000 promotes the assessment to Limit_Hit, even
if another window still has capacity. An unhit window at zero utilization
contributes 10000. Never default resets, switch sources, fetch data or
authorize work from stale data.

## Recovery and publication boundary

Rust noko-session/src/{claim,publication}.rs and noko-runner/src/dispatch/agent.rs
stage candidates under an attempt. runner/execution/recovery.rs distinguishes
claimed orphans from unaccepted replacements. RielaCore
DeterministicWorkflowRunner+Recovery.swift separates terminal resume from new
lineage. WorkflowRuntimePersistenceSnapshot.swift and
SQLiteWorkflowRuntimePersistenceStore.swift save session, messages, root output
and diagnostics transactionally. Keep these responsibilities in the host.

A durable host must resolve before acquisition, then conditionally persist
intent and serial under run, generation, owner and expected sequence before
invoking the worker. Never hold a transaction over a turn. Commit validated
output, receipt and charge once under that same fence and a unique attempt
key. Persist only approved application data and fixed receipt fields, never
launch capability, control, raw provider transcript or credentials. On stale
commit discard output and release it. On crash after intent with no receipt,
surface unresolved work, never reconstruct a Fresh grant. Terminal resume
returns the committed result. Explicitly authorized replacement needs new
lineage and serial. This local package provides no durable exactly-once claim.

## Integration and verification obligations

* External consumer tests import worker and exercise its public operation.
  Compare the 14 rows against independent literals and Miko round trips,
  all operation/output/tool combinations, both decision choices, malformed
  enums and IDs. Flip each authority, identity, path, revision, limit and
  consent individually. Assert exact reason, grant state and zero calls,
  charges and fixture markers before admission. Try forged routes, reentry
  from clock and sink, duplicate spend and cross-generation settlement.
* Run real pinned drivers only against absolute local synthetic executables
  under isolated scratch. Record exact argv, env, cwd, stdin and launch
  count independently. Verify model at thread/start and turn/start, schema
  object, prompt escaping, disabled tools and fresh sessions. Exercise
  fragmented lines, interleaved thinking, delta then snapshot, foreign
  IDs, early updates, ACK then EOF, failed status, tool and permission
  requests, late success, abnormal exit and valid Claude end_turn.
  Require exact receipt, callback order and result including approved=false.
  Test each rejected JSON shape and terminal classification separately.
* Withdraw access during startup, blocked write, progress and after answer
  before commit. Race cancel and deadline, regress clock near max(u64),
  refuse sink, exhaust each bound at cap and cap+1. Hold pipes open and
  ignore TERM in a slow fixture. Verify bounded escalation, descriptor
  baseline, group gone and no late callback. Use owned watchdogs, treating
  watchdog expiry as failure. Inject primary plus close failure via pure
  facts and verify both survive. Never require a live backend.
* Poison borrowed input after return, keep output through grant destruction,
  release twice, fail each allocator site and track balance. Verify no
  disclosure with synthetic sentinels. Exercise missing vs zero usage,
  repeated usage, max(u64) counts, NaN, infinity, all six source families,
  eight and nine windows, overlap, absent and exact resets, independent
  TTL expiry, token expiry, credits only and unsupported vendors.
* Model the pure transitions in Quint with two owners, two serials, tiny
  caps, stop races, late actions and independent history for uniqueness.
  Record init and each op, inputs, acceptance, effects and all observables.
  Replay through the public production transitions from a separate package.
  Compare every step from inputs alone. Prove in Lean the intersection
  implication, one-use and terminal invariants, publication conjunction,
  checked increments and freshness arithmetic over full field ranges.
  These proofs exclude OS behavior, Miko, allocator and codec correctness.
  Run reachability cases and pristine then single-field negative controls
  requiring the predicted semantic mismatch. Shrink reproducible failures
  and retain minimized regressions under tests.
* At implementation, check transitive imports with the package design helper
  for replay and worker, debug and optimized native tests, proof and axiom
  audit, seeded bounded model and replay. Record exact commands, bounds,
  seeds, complete .raven log paths and terminal statuses. Use checkout-hashed
  private scratch, pinned offline tools and foreground execution only.
  Keep repository-wide mise run test with the authorized integration run
  since its flowapi tests require a listener. No gate edits. This document
  records review obligations and makes no implementation or test-pass claim.

## R4 design retry report

This revision addresses F1–F4 for independent review only. Paths below
resolve under `.raven/durable/evidence.6pu_ekhj/` using `noko/` for
`docs/migration/references.tsv` and `riela/` for `docs/migration/riela.tsv`.

* Noko `design-docs/specs/design-aiagents-acp.md` and
  `impl-plans/active/{p6-acp-agents-typed-providers,muse-03-aiagents-muse-acp,muse-04-unified-usage,muse-05-adapter-and-server,muse-06-composition-wiring,muse-07-formal-policy-vectors}.md`
  inform the inventory above. Use the final `crates/ai-agents/noko-ai-agents/src/core/vendor.rs`
  and sibling `driver/` for the 14 identities. Keep the bounded IO of
  `utilities/usage/runner.rs` outside assessment. The two local drivers
  remain the only executable routes. The other twelve fail before launch.
* Riela `design-docs/specs/design-open-model-provider-routing.md` and
  `Sources/RielaAdapters/AgentGatewayNodeAdapter.swift:788–803` separate
  backend and provider. Compare Noko `crates/services/noko-adapter/src/agent_routes.rs`
  for the Cursor discrepancy. Explicit route rejection avoids guessing a backend.
  RielaAdapters `AgentGatewayACPV2Turn.swift:58–64` and `GatewayTurnLifetime.swift`
  motivate separate acceptance, completion and drain checks. Keep protocol
  and shutdown in Miko instead of porting either gateway.
* F1–F2 preserve the native distinctions among an empty object, reported
  zero and explicit exhaustion. Rejecting a valid empty object would discard
  usable windows. Dropping a fresh source limit on reset would erase an
  independent observation. Lean needs separate object and field presence,
  and `some 0` for every fresh explicit limit. F3 follows Noko
  `crates/ai-agents/noko-ai-agents/src/utilities/usage/mod.rs:440–449,513–517`
  on deriving status from hits. Rust defaults a missing hit flag at 100%.
  Here even an explicit false cannot override zero capacity. Only active
  windows participate. Keeping Available would hide exhaustion from status
  consumers. `assessment.odin` and `assessment_test.odin:26,82` still
  preserve Available and require alignment after review.
* Compare every fresh table row in Lean and Odin with absent, empty and
  measured credits where applicable. Include reset equality, TTL equality,
  mixed elapsed and live windows, a partial hit and full utilization without
  a hit. Compare status, presence and value, then check native retained fields.
  F4 requires a separate Lean `resultOutOfMemory` fact matching
  `worker/execute.odin` and `lifecycle.odin`. Inject it with each earlier
  failure separately and with both invalid output and usage. Require the
  first matching verdict, retained evidence, one spent grant, no output
  and no committed usage. Exercise parse Memory and probe failure separately.

### Recovery and service evidence

* RC3 pairs Noko `design-docs/specs/design-node-stall-recovery.md` and
  `impl-plans/active/p4-node-stall-recovery.md` with Riela
  `design-docs/specs/design-agent-prompt-overflow-guard.md` and
  `impl-plans/completed/prompt-overflow-guard-04-failure-kind-consumers.md:94–111`.
  Package admission, clock, lifecycle and usage tests distinguish local size
  rejection, expiry, driver failure, uncertainty and absent usage. Pending
  consumers must count launches after redacted handover assembly and provider
  rejection, distinguish inactivity from step exhaustion, fence retries after
  restart and deduplicate reversed usage events.
* RC5–RC7 use local deadline, stale ticket and Approved validation checks.
  Partial-write reconciliation, rerun provenance and revision-bound review
  convergence remain host tests. RC1, RC2 and RC4 need durable identity,
  suspended answer and timer transfer fixtures outside this worker.
* For `service.md` and `service.tsv` dispatch, Noko `impl-plans/active/p6-plugin-host-catalog.md:325`
  lost close evidence. The reconciliation at 1221 leaves underlying gaps
  open. Package dual-error tests preserve both kinds. Physical teardown
  and durable reconciliation still need independent verification. Read
  mixed-route line 1162 with Array Gather recovery at 1171 and
  `p6-server-http-graphql.md:903` with owned ingress at 905 and corrections
  at 969. CLI and GraphQL must still agree under competing claims and
  restart. Provider connector and credential renewal gates remain separate.

### Open replacement fixtures

The table covers excluded agents rows of `capabilities.tsv` and all provider
rows of `replacements.tsv`, using `replacements.md` and `deferred.tsv`.
Every outcome remains open. No historical disposition grants approval.
The `cli-differences.tsv` cases `noko provider save` and `noko model show`
still need catalog reachability and unavailable-choice checks. The provider
journey also requires model and cost discovery through Miko, a recorded
stream, cancellation and one charge.

| Exact legacy ID | Gate | Consumer and required fixture |
|---|---|---|
| ``vemna-feature:agent-gateway.md:17. Packaging and release (`scripts`, `packaging`, root)`` | bundle | Packaged CLI runs an isolated offline executable with no ambient discovery |
| ``vemna-feature:agent-gateway.md:14. CLI (`Sources/AgentGatewayAppCore`, `Sources/AgentGatewayCLI`, root)`` | control | CLI compares advertised routes with actual denial before launch |
| ``vemna-feature:agent-gateway.md:18. Documentation and project meta (not ported as code)`` | evidence | Catalog reviewer compares pinned vendor IDs and denied features with the offline route matrix |
| ``vemna-feature:agent-gateway.md:Pinned revision versus sibling checkout`` | evidence | Catalog reviewer compares pinned vendor IDs and denied features with the offline route matrix |
| ``vemna-feature:agent-gateway.md:Risks and hard parts`` | evidence | Catalog reviewer compares pinned vendor IDs and denied features with the offline route matrix |
| ``vemna-feature:agent-gateway.md:Surprises found while reading`` | evidence | Catalog reviewer compares pinned vendor IDs and denied features with the offline route matrix |
| ``vemna-feature:delta-53f3a229.md:Files on disk, env vars, SQLite, CLI, MCP/ACP`` | evidence | Catalog reviewer compares pinned vendor IDs and denied features with the offline route matrix |
| ``vemna-reference:agent-gateway.md`` | evidence | Catalog reviewer compares pinned vendor IDs and denied features with the offline route matrix |
| ``vemna-feature:agent-gateway.md:15. Tests (`Tests`)`` | provider | Worker runs scripted Claude and Codex turns with cancellation and one charge |
| ``vemna-feature:agent-gateway.md:16. Conformance tooling (`scripts`)`` | provider | External replay checks seeded ITF and Lean/Odin differential vectors |
| ``vemna-feature:delta-53f3a229.md:2.4 Model and provider catalog (Models view)`` | provider | Catalog, CLI and model view compare advertised costs and reject unavailable models |
| ``vemna-feature:delta-53f3a229.md:3.4 RielaCLI and RielaServer: model/provider catalog, pairing, remotes (14 + 5 files)`` | provider | Catalog, CLI and model view compare advertised costs and reject unavailable models |
| ``vemna-feature:delta-53f3a229.md:Models view`` | provider | Catalog, CLI and model view compare advertised costs and reject unavailable models |
| ``vemna-feature:gateways-c.md:1. Package manifest`` | provider | Launcher and workspace reject unsupported transport without ambient credentials or fallback |
| ``vemna-feature:gateways-c.md:Credential environment variables (names only)`` | provider | Launcher and workspace reject unsupported transport without ambient credentials or fallback |
| ``vemna-feature:gateways-c.md:Package manifest`` | provider | Launcher and workspace reject unsupported transport without ambient credentials or fallback |
| ``vemna-feature:gateways-c.md:Platform notes`` | provider | Launcher and workspace reject unsupported transport without ambient credentials or fallback |
| ``vemna-feature:delta-53f3a229.md:BotsGraphQLProvider (GraphQL provider with remote forwarding)`` | remote | Remote client switches endpoints and discards a delayed revoked reply |
| ``vemna-feature:delta-53f3a229.md:Model/provider catalog CLI, pairing, remotes, serve`` | remote | Remote client switches endpoints and discards a delayed revoked reply |
| ``vemna-feature:delta-53f3a229.md:Remote forwarding provider and routing glue for bots GraphQL`` | remote | Remote client switches endpoints and discards a delayed revoked reply |
| ``vemna-feature:app-web.md:S8. Web API projection, route table, console GraphQL provider`` | service | GraphQL compares route denial and zero launches with CLI |
| ``vemna-feature:delta-53f3a229.md:3.3 RielaCLI: bot commands, BotsService, GraphQL provider, jobs, run-time glue (23 files)`` | topic | Bot service reopens two isolated topics and denies launch from a paused topic |
| ``vemna-feature:app-web.md:A7. Assistant (in-app agent chat)`` | turn | Conversation client races confirm and dismiss and retains one receipt |
| ``vemna-feature:delta-53f3a229.md:`riela ask` CLI, GraphQL provider glue, remote provider`` | turn | Conversation client races confirm and dismiss and retains one receipt |

### Verification status

The unchanged package passed 54 tests with memory tracking, exit 0,
full command and log in `.raven/agentpolicy-design.vn81vqqo/unit.log`.
This baseline includes the two conflicting F3 assertions. The prior
`.raven/noko-agentpolicy-check.log` ends at exit 1 with differential,
allocation, worker, model/replay and negative controls incomplete.
No new proof, model or consumer pass is claimed. The repository-wide
`mise run test` includes network listeners outside this offline stage.
Design review and the command gate remain open.
