# One local Codex turn through Noko

Astra design and stage report for R4, Darwin. Proposed for review. No prior
codexturn design, review, tests or check log was present. Approval here would
cover the two local consumers and their shared turn boundary only.

## Contract

For each authorized AI invocation or issued workflow agent ticket, permit at
most one worker entry, one child and one turn/start. A rejected grant permits
none. Every accepted invocation that returns has exactly one terminal decision,
including setup failures. Only matching, fully returned, verified success can
publish one answer and at most one usage sample. Stop, loss of ownership and
ambiguous delivery never enable another launch. Cleanup outlives logical
cancellation. No promise of exactly-once remote execution or recovery after
process death.

### Operator interface

Add these forms to the existing run commands. PATH is an executable. All
directories are caller-provisioned. Square brackets denote optional groups.

    noko ai run --codex PATH --authorize-launch --restricted-profile --workdir DIR --home DIR --codex-home DIR --model NAME [--deadline-ms N] [--usage] [--approved-json] (--prompt-stdin | -- PROMPT)
    noko workflow run --codex PATH --authorize-launch --restricted-profile --workdir DIR --home DIR --codex-home DIR --model NAME [--deadline-ms N] [--max-steps N] [--usage] FILE

The first run-tail word selects the Codex grammar. Sole run tail
`--codex-help` prints the respective line above without indentation plus LF,
then a line `--restricted-profile asserts a tool-disabled executable and isolated directories.`
plus LF, exit 0. Preserve all existing help, version, Claude, file-only
workflow and sibling command bytes. Keep cmd/noko's existing exact routes.
Never search the opaque prompt, stdin or file for options. Other positions
of the selector in the options region are usage errors. After PATH allow
any option order before operands, separate nonempty values, each once.
Reject mixed selectors, equals forms, missing or extra fields, dash-leading
option values or file, NUL, unknowns, duplicate flags, ambiguous prompt
sources and numeric overflow. Use existing argument bounds. Unsigned ASCII
decimal only. Deadline 1..300000 ms default 300000, steps 1..256 default 256.
Stdin is nonterminal, read once through EOF or byte 65537 with the existing
interruptible read loop. Preserve whitespace. No prompt in child argv.

The invocation selects **all** local agent effects, including fanout and
join. No provider fields in noko-local-v1. Preserve full graph validation,
step charging, ordered gather and ticket checks in flowrun/design.md.
An authorized literal-only plan makes zero calls. Structured AI mode
requests agentpolicy.Output_Mode.Approved and emits exactly
`{"approved":true}` or `{"approved":false}` plus LF. False is valid data.
It grants no execution rights. Otherwise print the final validated text
verbatim plus LF once. Workflow intermediate answers stay internal.

With --usage write one bounded ASCII line to stderr per accepted successful
Codex effect, in issue serial order, before final output or diagnostic.
Retain accepted previous successes if a later step fails. No line for a
failed or revoked effect. Without the flag retain typed accounting only.

    noko: codex usage serial=1 input=0 output=3 cached=? total=7 reasoning=? window=? cost_usd=?

Each field is unsigned decimal without padding when present, otherwise
`?`. LF terminates the line. Use the final worker sample, never sum stream
snapshots or infer totals. Pinned Codex emits the six integer fields above
and no price. Preserve the full normalized presence mask in memory. A
successful turn with no measurements prints all unknowns and commits no
measurement. No totals ledger, estimates, subscription fetch or billing.

## Composition and authority

Use one package odin/codexturn with pure value transitions and a Darwin
host file. aicli and flowrun import it directly. Keep cliargs, adapter,
Miko agent and agentpolicy unchanged. No reverse dependency on consumers.
A second adapter.Step_Outcome translation would fabricate Claude evidence
and lose policy ticket and usage facts. A separate JSON-RPC client would
duplicate Miko. Use odin/agentpolicy/worker/execute.odin's closed switch
exclusively. No driver parameter in the public launcher.

* `Profile` borrows executable, cwd, home, codex_home, model, consent and
  restricted-profile assertion. `Input` binds policy.Ticket, base prompt,
  optional redacted prior serial, output mode, result cap and remaining ms.
  Require the exact surface cap and reject any unsupported mode.
  `Hooks` borrows context,
  cancellation and monotone ms readers and optional synchronous metadata
  sink. `preflight(profile, mode, limits) -> Code` checks static fields,
  including filesystem checks below, without issuing any grant.
  `run(profile, input, hooks, allocator) -> Result` repeats admission for
  typed callers and returns by value. `release(^Result)` wipes owned bytes,
  frees with the saved allocator and zeros the handle, safe twice.
* `Result` carries Code, expected ticket, copied receipt facts (worker
  admission/reason, vendor, attempts, charged, primary and close kinds,
  cause, verdict, cleanup, unknown_outcome, unresolved, stop, events and
  bytes), optional owned text or present boolean, and optional normalized
  agent.Usage. No pointers to owners, raw errors or retained callbacks.
  Use a separate presence bit for a returned receipt. Before dispatch
  absence cannot look like success. Keep helpers private.
* aicli/decide.odin and flowrun/decide.odin branch on the exact selector
  before the old grammar. Reuse cliargs option specs and fixed storage
  in AI, flowrun's bounded cursor in workflow. Use a tagged request,
  never infer a route from empty paths. In aicli/run.odin use the existing
  host IO and signals with a distinct checked Codex branch before Claude
  authorization. In flowrun/cli.odin and run.odin carry a separate optional
  profile in the run configuration, mutually exclusive with the existing
  Claude grant. Reject both even via typed calls. Check before scheduler
  effects. In host_darwin.odin switch on the admitted run route before
  adapter.authorize. Complete through job_complete and existing settlement,
  including failures. No worker writes CLI streams.
* AI uses a private namespace with attempt fields and serial all 1.
  Workflow maps (run, generation, owner, execution, step, node) to
  (run ID, 1, issue serial, issue serial, step index + 1, node index + 1)
  widened to u64 before addition. Serial equals the nonzero issue serial.
  Retain the original full flowrun ticket including wave and index for
  settlement. Require fresh run IDs across shared channels. One stable
  slot per live owner, no reissue for the same ticket even on error.
* Consent authorizes the explicit launcher and either the AI input or
  the validated plan's derived prompts only. Restricted profile is a
  separate operator assertion disabling shell, patches, web/network
  tools, MCP, apps, subagents and dynamic tools, with a trusted stable
  workspace and private directories. Never set these bits from workflow
  values. No OS confinement claim. An authorized executable can itself
  contact its provider. Tests exclusively use local fakes.
* Require clean absolute UTF-8 paths 2..1023 bytes, no NUL, empty,
  dot or parent components or trailing slash. Use bounded Darwin stat,
  access and realpath checks for regular executable, searchable cwd and
  private searchable writable home directories. Require canonical paths,
  distinct disjoint HOME and CODEX_HOME strictly below cwd, reject aliases
  including matching directory identities. Reject unsafe or inaccessible
  paths before calling the worker. Trust the operator to prevent directory
  replacement during execution. Model ASCII
  `[A-Za-z0-9][A-Za-z0-9._:-]{0,127}`. No probing, login, config copying,
  auth writeback, resume, PATH lookup or environment passthrough.
* Build independent immutable policy.Launcher and Workspace from the
  trusted profile, local IDs and revisions 1 within this private run,
  restricted_profile, isolated, allow_launch and allow_read only on
  successful checks. Set all three operation/output masks to just Turn
  and the selected mode. Bind Policy to consent, exact Request, matching
  revisions, paths, launcher and workspace. Request vendor `codex`,
  .Turn, .NoTools, .Deny_All, features zero, decision unspecified.
  Use policy.resolve with a fixed valid placeholder prompt and private
  ticket for static validation only. Discard that route. Resolve the
  actual exact assembled prompt and ticket before policy.grant_issue,
  use a fresh zero Grant and Control with the matching ticket,
  then call worker.execute once. Rejection at any boundary is final.
  Worker re-resolves and reserves, calls agent.run_turn(max_attempts=1)
  with codex.driver, and spends on finish. Child argv [PATH, app-server],
  env exactly HOME and CODEX_HOME, cwd as granted.

## Failure order and resources

1. Help and grammar first. Set up host IO and signals. Workflow reads
   and compiles once with existing error order before authority. Check
   static authority before AI stdin or any plan effect. Then check
   final prompt 1..65536 UTF-8 bytes, nonblank, no NUL. Test size before
   scanning. No truncation or spill. For RC3 expose a pure bounded
   `assemble(base, optional prior_serial, dst) -> (text, Code)` used by
   run. Ordinary inputs pass through. A typed redacted handover may append
   only LF and `previous_attempt=N` for a positive u64, never original
   history, error or tool content. Check remaining space before append.
   No CLI retry mode. A dynamic joined prompt can exceed the limit after
   earlier work. Reject before that agent's grant and count its launches
   separately. Keep workflow step_limit distinct.
2. Start one monotone budget before input IO, include queueing and
   preflight. Preserve earlier latched stops. Sample revocation, cancel,
   then expiry before issue, immediately before execution, at progress,
   and after return before publication. Equality or clock regression
   expires. Use elapsed subtraction with guards, no deadline addition
   overflow. Pass only remaining time to worker. Preserve outer deadline
   through workflow scheduling. A heartbeat never renews time or steps.
3. Worker is synchronous. Use one owned joinable monitor per live call,
   started before worker entry with a readiness handshake. It observes
   the existing host signal flag and job_stop_requested even during silent
   startup or a blocked pipe, at most 20 ms between requested polls.
   Only atomic control_cancel/control_revoke may touch Control across
   threads. Latch outer timeout separately before requesting cancellation.
   Worker owns all lifecycle writes. Signal handlers only set flags.
   Stop monitor via atomic done and join on every path before freeing
   context. Failed monitor creation prevents launch. A preexisting stop
   prevents entry. A race after the final check may start one child.
   Revoke siblings on scheduler stop, retain storage through physical
   joins. No detached waits.
4. Stream only worker.Progress metadata (exact ticket, consecutive
   ordinal from 1, allowed kind and byte count). Reject mismatch, unknown
   kinds, overflow or refused sink immediately, latch the cause and
   return false. No raw delta, reasoning, warning or error forwarding.
   Use worker limits 4096 events, 1048576 delivered bytes, result 65536
   AI or 4096 workflow, deadline as above, ceilings no larger than these.
   Miko separately caps frames at 1 MiB and session stdout at 8 MiB,
   startup/turn backstops remaining + 1000 ms, interrupt settlement 500,
   TERM grace 500 and reap observation 2000. Reap overrun retains ownership
   until returned. These are IO limits, not a hard RSS or exit guarantee.
5. After actual return require admission Ok, matching nonzero ticket
   on receipt and lifecycle, Codex vendor, spent grant, Done, charged,
   one attempt, no stop cause or primary/close error, cleanup clean,
   Ok verdict, published, End_Turn, valid output and usage, neither
   unknown_outcome nor unresolved. Require exactly the selected output
   shape and usage_committed iff the normalized presence set is nonempty.
   Recheck text bounds, encoding and nonblank. .Approved validates a
   single boolean key in worker/result.odin. No success from ACK, EOF,
   event text, process status or interrupt reply. No fabricated recovery
   of discarded worker data. Retain both error kinds even when stopped.
6. Keep first stop. Otherwise handle missing, stale or inconsistent
   receipt identity as internal. For a matching receipt record worker
   cause, primary, close, terminal,
   result and usage in agentpolicy/lifecycle.odin order. Distinguish a
   .Codex primary with definitive driver outcome (provider_error) from
   actual unknown delivery (ambiguous). An unresolved charged failure
   is a conservative reconciliation flag even for a known rejection.
   Keep it independent of driver uncertainty. On charged invalid evidence
   or lost ownership conservatively set unresolved. Never retry, replenish,
   switch to Claude or enter a success continuation. No parsing provider
   prose to infer prompt size.
7. Keep existing workflow grammar, file, validation, step and output
   error codes. For the new grammar use fixed stderr
   `noko: ai run: CODE` or `noko: workflow run: CODE` plus LF once.
   Usage (including missing required flags) exits 2, cancelled or revoked
   130, timeout 124, everything else 1. Static authority failure maps to
   denied, invalid final prompt to invalid_prompt, oversized to
   prompt_too_large, stdin failure to io, worker permission/tool denial
   to denied, malformed protocol to protocol, limits to limit, invalid
   output/usage or stop evidence to unverified, allocation to
   out_of_memory, monitor or ownership fault to internal, close alone to
   cleanup_failed, other driver failures to failed. For simultaneous
   facts a latched stop wins, then inconsistent ownership, then driver
   uncertainty, then the ordered worker errors above. Thus a protocol
   fault after a send without definitive evidence prints ambiguous and
   retains Protocol in the typed result. A startup protocol fault with
   no unknown flag prints protocol.
   Preserve typed details even if the CLI shows only one code. Workflow
   freezes the first coordinator failure and its detail before draining.
   On write failure allow a prefix, exit 1 and best-effort write_failed
   once, no recursive reporting, replay or result mutation. Never print
   paths, prompts, child stderr, identifiers from wire, or raw events.

Borrow argv, plan, profile, hooks and prompt until joined. Use checked,
stable per-call allocation for Grant, Control, monitor state and scratch.
One AI call or at most two concurrent workflow calls. Use thread-safe
allocators or separate thread contexts. Reserve destination and report
storage before launch. Keep one 65536-byte assembly buffer per call,
65537-byte stdin buffer, at most 256 fixed usage slots and one 256-byte
format buffer. No event list. Retain flowrun's two 196633-byte buffers,
eight 4096-byte slots and owned final copy. Check before add, multiply,
index or narrowing. Copy accepted worker text while live, defer
worker.release with original allocator on all returns. Copy job data and
receipt before release and atomic completion. Only coordinator accepts
usage after ticket settlement. Wipe private temporary prompt and result
storage on release. Never wipe borrowed caller data. Roll back partial
allocation in reverse order. No missing join on OOM or failed sibling.

## Production transitions and review obligations

Expose pure, single-writer value operations for native and replay use.
State contains expected Ticket, phase (New, Ready, Active, Stopping, Done),
entry and terminal counts (u8), first cause, progress counters, charged,
uncertain, unresolved, code, publish and usage bits. No IO or text in
the transition record. The host constructs facts from real checks.

| Operation | Accepted effect |
|---|---|
| begin(ticket, admission) | New only. Invalid authority or setup failure seals one denial. Valid identity and verified admission bind Ready. |
| enter(ticket, stop) | Matching Ready only. Pending stop seals without entry. Otherwise mark Active and increment entry before returning the sole execute permission. |
| observe(ticket, ordinal, kind, bytes, sink_ok) | Matching Active only. Validate before increment. Bad delivery latches stop and refuses further progress. |
| stop(ticket, cause) | First nonempty stop seals Ready or moves Active to Stopping. Never releases a live borrow. |
| finish(ticket, returned, facts) | Only matching Active or Stopping after physical return. Apply the success conjunction above or freeze one failure. Set terminal count to one. |

Wrong caller tickets, duplicate calls, premature finish and every action
after Done leave state unchanged and return no permission. A malformed
receipt returned **by the actual owner** is passed under the expected
ticket with invalid facts and terminates as failure. A foreign callback
fails its sink and the owner stops its own turn. No abandoned Active state.
If setup fails after begin but before enter, use stop with the setup code.
Physical release is separate. One coordinator consumes each success edge
once. An accepted prior workflow result remains accounted if a sibling
subsequently fails. Late drained successes cannot count.

Prove by induction over arbitrary action lists from New that entries and
terminals are each at most one, preflight denial implies zero entries
(an in-turn permission refusal can follow entry), usage implies
verified publication, publication implies matching return and every required
fact, Stopping cannot publish, uncertainty forbids publication and future
entry, Done absorbs all inputs, and accepted return gives exactly one
terminal. Prove checked counter bounds and final assembly fit including
equality. Termination assumes the host returns and the owner calls finish.
Lean covers the abstract predicates. Native checks must establish their
binding to Miko, OS cleanup and the two CLI call sites.

Quint with Rust backend should explore both ticket identities, two event
slots, zero/exact/excess bytes, success and each independently missing
fact, permission refusal, cancellation before and after enter, timeout at
equality, loss after partial delivery, stale and double finish. Record init,
operation, all inputs and every observable including execute permission.
Exercise directed witnesses and seeded traces through an external Odin
consumer using actual transitions. Compare every field initially and after
each action. Reject malformed traces. Preserve seed, bounds and minimized
regressions. For denial, terminal count, uncertainty and usage independently
run pristine, single-fault mutant and restored proof/replay cases. Require
the predicted theorem or field mismatch, never a build error or timeout.

## Offline acceptance matrix

Use the linked odin/cmd/noko in debug and optimized builds, tracking and
failing allocators, package dependency helper and existing consumer tests.
Inspect transitive imports for both hosts through codexturn to worker and
Miko Codex, with cliargs and Miko agent remaining provider-free. Each
scenario below needs independent exact exit/stdout/stderr and fixture
records of actual exec count, request IDs and child shutdown. A charged
dispatch is not a process counter. Use synthetic data, native fake
executables to inspect raw envp, controlled pipes, launch barriers and
owned bounded watchdogs. A watchdog expiry fails the test.

* Both commands, both selectors separately. Assert unchanged Claude and
  adjacent help/version goldens. Poison ambient PATH, HOME, CODEX_HOME
  and token names. Check only the granted two env entries, argv and cwd.
  Refuse mixed, repeated, omitted and unsupported flags, invalid paths,
  symlink escape, alias homes, untrusted profile, unsupported feature,
  malformed last node on untaken branch, changed ticket/revision/prompt,
  expired budget or pre-cancel. Require zero child markers and zero
  worker entries for preflight denials. Confirm a literal prompt containing
  flags cannot authorize anything.
* Script initialize 1, initialized, ephemeral thread/start 2 with granted
  model, cwd, read-only sandbox, approvals never, web search disabled and
  empty MCP servers. Bind returned IDs and inspect turn/start 3 including
  exact escaped prompt and optional schema. Fragment UTF-8 lines, deliver
  delta then replacement snapshot, competing foreign IDs, repeated usage
  and matching completed followed by another completion and late delta.
  Expect only the sealed answer and final usage once. Check absent, zero,
  max u64, partial and inconsistent totals. Exercise false approval,
  escaped duplicate key, extra property and nonboolean. Test progress
  order, rejection and secret sentinels with an importing caller.
* Before sealing, inject invalid UTF-8, duplicate envelope keys, bad ID
  aliases, mixed result/error, negative or overflowing counts, malformed
  delta, bad status, tool/approval requests, truncated or excessive frames.
  Require failure without text or usage. Well-formed foreign, unscoped
  or unknown notices cannot satisfy completion. ACK then EOF, partial
  write loss and silence after ACK must not retry or substitute a driver.
  Distinguish malformed active input from ignored post-terminal data.
* RC3 test 65535/65536/65537 final bytes including a redacted suffix,
  multibyte input and stdin, zero launches on overflow. Compare a fake
  provider rejecting turn/start with a synthetic oversized-input error
  after one launch, a silent deadline, step_limit and a lost response.
  Require independent cause and uncertainty. No sentinel in logs or
  snapshots. Current policy checks include worker_oversized_prompt_does_not_reserve,
  codex_denied_calls_do_not_launch and worker_sentinel_not_disclosed_on_failure.
  These do not cover the new consumers. No independent idle watchdog in
  this finite runner. Test inactivity using silence until deadline.
  Explicit smaller retries, heartbeat-only recovery, depleted allowance
  on restart and reverse receipt accounting remain runhost/agentusage work.
* Exercise literal to Codex to equality branch, verify exact next prompt
  and no unchosen launch. Run two concurrent Codex children with reverse
  completion then one ordered join. Check per-serial usage order. Deny an
  oversized escaped gather before join. Force one failure with a stalled
  sibling. Exercise INT, TERM, HUP, deadline, revocation, blocked stdin,
  blocked child writes and ignored TERM. When bound and writable require
  at most one interrupt 4 with both IDs. Check no surviving group, threads
  or descriptors, cleanup failure after good text, simultaneous primary
  and close error, late completion and no second publication. RC5 covers
  these local loss and deadline cases. Crash between write and receipt,
  reopen and reconciliation remain pending durable tests.
* Fail each allocation and thread start, including second child setup.
  Poison released inputs, retain output across teardown, double release,
  force EPIPE and short writes. Compare pristine and deliberately wrong
  same-size output, launch and usage oracles. Use marker barriers for
  GAP-P716C3A-02 and GAP-P7H1-03 in issues.tsv even though later P10
  checks superseded the historical load failures.

## Migration evidence and decisions

Map docs/migration/references.tsv paths to N =
`.raven/durable/evidence.6pu_ekhj/noko/` (a5e62e1) and riela.tsv paths to
R = `.raven/durable/evidence.6pu_ekhj/riela/` (627cecc). Archived plans
are evidence only. The following are relative to those roots.

* N design-docs/specs/design-aiagents-acp.md and
  impl-plans/active/p2-aiagents-codex-antigravity.md delegate the Codex
  workload to impl-plans/completed/p2-09-codex-driver.md. In
  crates/ai-agents/noko-ai-agents/src/driver/codex/ session.rs:158–174,
  205–209, 310 and 424–467 cover interrupt, isolated home, session start
  and cancellation. mapper.rs:111–112 reads token totals. home.rs:161
  and appserver.rs:80 show ambient home and subscription concerns.
  Keep correlated app-server and scoped usage. Replace long-lived reuse,
  auth staging and write-back with one ephemeral restricted turn.
* N impl-plans/active/p6-acp-agents-typed-providers.md and
  impl-plans/active/muse-04-unified-usage.md separate routing and
  subscription measurement. crates/services/noko-adapter/src/agent_routes.rs,
  permission.rs, worker_exec.rs and stdio_framing.rs motivate fail-closed
  monitored execution. Replace interactive permission replies and worker
  transport with denial and local Miko supervision. No remote substitution.
  R Sources/RielaAdapters/AgentGatewayNodeAdapter.swift:155,233 projects
  usage and result. Sources/RielaAdapters/AgentGatewayACPV2Turn.swift:51–96
  distinguishes watchdog, errors and stop reason. Sources/RielaAdapters/GatewayTurnLifetime.swift
  retains executor ownership after disconnect. Keep that outcome through
  foreground Miko teardown and joined monitors instead of an ACP bridge.
* N design-docs/specs/design-node-stall-recovery.md,
  impl-plans/active/p4-node-stall-recovery.md and
  crates/core/noko-runner/src/runner/dispatch/handover.rs bind predecessor
  history to recovery. R design-docs/specs/design-agent-prompt-overflow-guard.md,
  impl-plans/completed/prompt-overflow-guard-04-failure-kind-consumers.md:94–111
  and Sources/RielaCore/DeterministicWorkflowRunner+PromptGuard.swift
  separate composed size, spill and explicit retry. Choose bounded
  rejection over spilling sensitive content. R
  design-docs/specs/design-codex-unified-exec-event-blackout.md and
  design-docs/specs/design-codex-unified-exec-stall-followup.md report
  cancellation and silent eventual success respectively. Compare
  impl-plans/completed/codex-unified-exec-stall-followup.md. Silence
  alone proves neither failure nor safe re-execution. Miko exposes
  .Codex without a reliable overflow subtype. Provider-specific overflow
  classification remains open even when the synthetic rejection is known.
* service.md and service.tsv dispatch, N
  impl-plans/active/p6-plugin-host-catalog.md:325 lacks the underlying
  close outcome. The controlled timeout did not establish its cause.
  Line 1162 and Array Gather recovery at 1171 distinguish local recovery
  from external mixed routes. Provider lines 721–722 separate synthetic
  pricing/generation/transcription from live coverage. Reconciliation at
  1221 preserves underlying gaps. N impl-plans/active/p6-server-http-graphql.md:903
  precedes owned ingress at 905 and citation corrections at 969.
  Package receipt and dual-error checks cannot close P6. Both CLI paths
  are pending here. GraphQL parity, competing claims, late publication
  after restart, credential renewal and connector gates stay open.
  RC1, RC2, RC4, RC6 and RC7 require other durable or service consumers.

### Inventory disposition

capabilities.tsv rows `vemna-plan:active:p2-aiagents-codex.md` and
`vemna-feature:agent-gateway.md:Codex vendor: current approach and the ACP-adapter approach`
need both recorded consumer runs. `cli:hook codex` is a separate hook,
still open. cli-differences.tsv:58–59 and assignments.tsv leave
`noko model show` and `noko provider save` to catalog and configuration
tests including unavailable selection. No implicit model discovery here.

All excluded agents rows and provider replacements below remain **open**.
The consumer and discriminator define the replacement check under
replacements.md, replacements.tsv or deferred.tsv. No waiver carries over.

| Exact ID | Gate, consumer and unresolved fixture |
|---|---|
| ``vemna-feature:agent-gateway.md:15. Tests (`Tests`)`` | provider, both CLIs replay fixture, cancel and count one terminal |
| ``vemna-feature:agent-gateway.md:16. Conformance tooling (`scripts`)`` | provider, external replay rejects a second terminal and wrong charge |
| vemna-feature:gateways-c.md:1. Package manifest | provider, linked command selects pinned driver without discovery |
| vemna-feature:gateways-c.md:Package manifest | provider, package consumer rejects unavailable transport |
| vemna-feature:gateways-c.md:Credential environment variables (names only) | provider, fake child rejects ambient token names |
| vemna-feature:gateways-c.md:Platform notes | provider, Darwin launcher reaps stalled group, other platforms unverified |
| vemna-feature:delta-53f3a229.md:Models view | provider, UI distinguishes absent price from zero |
| vemna-feature:delta-53f3a229.md:2.4 Model and provider catalog (Models view) | provider, CLI and UI reject unavailable model |
| vemna-feature:delta-53f3a229.md:3.4 RielaCLI and RielaServer: model/provider catalog, pairing, remotes (14 + 5 files) | provider, paired clients agree on recorded costs and revocation |
| ``vemna-feature:agent-gateway.md:14. CLI (`Sources/AgentGatewayAppCore`, `Sources/AgentGatewayCLI`, root)`` | deferred control, CLI discovery versus actual denied launch |
| ``vemna-feature:agent-gateway.md:17. Packaging and release (`scripts`, `packaging`, root)`` | deferred bundle, installed binary on clean profile runs fake child |
| vemna-feature:agent-gateway.md:18. Documentation and project meta (not ported as code) | evidence, reviewer compares help with restricted launch |
| vemna-feature:agent-gateway.md:Pinned revision versus sibling checkout | evidence, dependency audit identifies pinned Miko in linked command |
| vemna-feature:agent-gateway.md:Risks and hard parts | evidence, reviewer checks held pipes and ambiguous send |
| vemna-feature:agent-gateway.md:Surprises found while reading | evidence, reviewer checks ACK followed by EOF |
| vemna-reference:agent-gateway.md | evidence, route reviewer compares launch and denial matrix |
| vemna-feature:delta-53f3a229.md:Files on disk, env vars, SQLite, CLI, MCP/ACP | evidence, host audit checks credential isolation and denied MCP |
| vemna-feature:app-web.md:S8. Web API projection, route table, console GraphQL provider | service, GraphQL and CLI deny same grant with zero starts |
| vemna-feature:delta-53f3a229.md:Remote forwarding provider and routing glue for bots GraphQL | remote, revoke while forwarding and reject late answer |
| vemna-feature:delta-53f3a229.md:BotsGraphQLProvider (GraphQL provider with remote forwarding) | remote, endpoint switch cannot accept stale reply |
| vemna-feature:delta-53f3a229.md:Model/provider catalog CLI, pairing, remotes, serve | remote, revoked pair cannot invoke local substitute |
| vemna-feature:delta-53f3a229.md:3.3 RielaCLI: bot commands, BotsService, GraphQL provider, jobs, run-time glue (23 files) | topic, paused topic denies dispatch |
| vemna-feature:app-web.md:A7. Assistant (in-app agent chat) | turn, confirmation race publishes once |
| ``vemna-feature:delta-53f3a229.md:`riela ask` CLI, GraphQL provider glue, remote provider`` | turn, CLI and service preserve receipt across removal |

## Verification status

Design only. No implementation, model, proof, CLI or integration pass
claimed. The later implementation gate must retain complete foreground
logs, exact commands, pinned revisions, terminal statuses and seeds under
.raven, with checkout-hashed isolated scratch. No partial log counts.
The repository-wide mise run test includes test:flowapi loopback listeners
outside this offline design assignment. Review and command gates are pending.

The design inventory check exited 0. SHA-256 matched all nine cited N
and five cited R inventory documents. The union of excluded agents rows
and provider replacements contained 24 exact IDs with matching gates in
the table. Complete log at `.raven/codexturn-design.yjYpybj5`. This checks
source identity and table coverage only.
