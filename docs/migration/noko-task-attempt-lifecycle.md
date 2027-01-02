# Local task attempts

First design only. Implementation waits for explicit approval from read-only
design review. No check has run. This covers `Cli.task.takeover` and three
Operate mutations on Darwin. It grants no execution or launch authority.

## Reference and local scope

At Noko `a5e62e1aa6e2420f1a24de437dcba95ebf516340`, workstore
`takeover::reserve` checks the latest sealed handover, reconciled source,
workflow, placement, pending decisions and budget. It transfers the seal
once. It creates a prepared, authorized successor directly. The separate
reserved launch path exchanges a single-use launch token. Heartbeat never
performs that exchange. Report checks a live binding and trusted evidence
or reads an exact unexpired receipt. The GraphQL disk provider checks the
authenticated actor and host. The CLI also ran a workflow after reservation.

Implement the local operator move only. Use a real committed unmanaged
workboard Task in Waiting_User after In_Progress. Require explicit handoff
of that exact revision by the private store operator. The operator supplies
a sealed local source record with the takeover grant. Bind directory device
and inode, topic, task, revision, edit version, content digest, handover ID,
source attempt and session IDs, generation, prior fence, workflow identity,
resume step and reconciled outcome. Require a nonempty resume step, matching
source supersession fence and no outstanding claim or live source lease.
Seal the required step and deliverable IDs with the resume contract.
Check a versioned canonical digest over all fields. Persist the source and
transfer together. For first import the operator attests the predecessor.
The digest alone proves no authority. Never synthesize history from a lane,
guess IDs or bootstrap from request data. Reject duplicate IDs, conflicting
history and replacement imports. Require the latest matching sealed source
when history exists. Omitted handover ID selects only that bound source.

This local import trusts the store owner and does not verify a remote
workflow history. Reject signed managed tasks, packet creation and answers,
scheduled or trait-dependent transfers, unknown policy, missing checkpoints,
pending cancellation, suspension, forced orphaning, credential recovery,
snapshotless release, clone, remote serve, manager and provider modes.
No automatic reclaim on expiry or lost response. No fabricated node start,
workflow admission, agent, process or external effect. Leave those gaps open.

## Entry and authority

Use one exact `task` hook beside the work branch in `odin/cmd/noko/main.odin`.
Keep the parser and host in separate files. Share that hook with other task
lanes at integration. Preserve work serve list, show and lanes, all earlier
task routes, help, operator IDs and spellings. Reserve these local forms.

```text
noko task serve --attempts --store ROOT --topic TOPIC --task ID --revision R --profile local --target local --operation FIELD --write --expected V --principal ACTOR --host HOST --once
noko task takeover ID --handover-id HID --endpoint http://127.0.0.1:PORT/graphql
```

FIELD is exactly one of the three mutation names below. Freeze one local
operator write grant with canonical workcli operands, expected board version
V and task revision R. Use inherited private pipe FD 3 for the binding.
Read one strict JSON object of at most 32 KiB through EOF under the service
deadline. Reject duplicate and unknown keys. It must repeat the grant and
opened directory identity expectation. Require the source above for takeover.
For later calls require attempt, session, generation and original lease fence.
For report require an explicit settle or receipt-only grant. Only settle
can write and requires the independent operator evidence below.
Validate framing, exact fields and agreement before bind. Trust only the
operator launching the service to associate the fresh bearer with this
principal and placement. A caller with a bearer alone cannot select a grant.
Reject missing, duplicate, reordered, mixed or extra modes and flags before
stdin, store or socket access. Help is offline. Usage exits 2.

Reuse Oneshot, runtimesession, catalog secret and Host checks, stable mount
principal, 64 lowercase hex bytes plus LF and EOF, ephemeral IPv4 loopback,
one URL line, one consumed exchange, deadlines and cleanup. Keep 401 on
failed identity and existing handled, failure and timeout exits 0, 1 and 124.
Require exact principal identity and live checked first dispatch. Denial
consumes the shot. No board open before authentication, document validation,
selection, coercion, scope and binding checks possible without disk.

The CLI is a real client of that one-shot grant. Read bearer via private
stdin. Accept only the literal loopback form above with canonical valid port.
No DNS, proxy, redirects, retries or secret flags. Send the takeover mutation
with variables. Validate the entire response, binding and errors. Pass the
lease token only to a private output pipe on client FD 3 with one LF.
Check pipe type and direction before sending. Print bounded nonsecret
committed IDs, fence and times.
Exit 0 only on success and 1 on refusal or I/O failure. Report uncertain
delivery after commit. Never retry a claim on lost acknowledgement.

## GraphQL contract

Mount only the granted mutation through pinned `vendor/odin-graphql`.
Use its parser, operation selection, variable and input coercion, selected
fields, resolver and response writer. Preserve service budgets and one root.
Check aliases, fragments, directives and response bounds before mutation.
Reject ambiguous keys, repeated effects, mixed documents and unrelated roots.
Leave `taskHandover`, `tasksAwaitingHandover`, `requestTaskHandover` and
`answerTask` to the packet lane. Keep `workList`, `workShow` and `workLanes`
unchanged. Use these historical selections.

```graphql
mutation Take($input: TakeoverTaskInput!) {
  takeoverTask(input: $input) {
    hostId attemptId sessionId fence expiresAt heartbeatToken heartbeatMs
    packet { handoverId taskId digest reasonKind resumeStepId }
    errors { code message }
  }
}
mutation Beat($id: String!, $token: String!) {
  heartbeatAttempt(attemptId: $id, token: $token) {
    attemptId fence expiresAt fenced errors { code message }
  }
}
mutation Finish($input: ReportAttemptInput!) {
  reportAttempt(input: $input) {
    attemptId taskState decisionKind handoverId errors { code message }
  }
}
```

Require takeover `taskId`. Optional `handoverId`, `principal`, `hostId` and
`traits` can only confirm the grant. Use empty local traits, absent backend
and model and absent or false `forceOrphan`. Require selection of the token
once for a claim. Project packet metadata from the verified local source.
Require report `attemptId`, `token`, `snapshot` and `deliverables`. Use bounded
object values and an ordered object list. Keep String IDs, Int fence and
heartbeatMs, RFC3339 UTC expiry and Boolean fenced. Refuse lossy conversion.
Return selected values only. Preserve transport errors. Domain errors carry
fixed `not_found`, `invalid_input`, `conflict`, `unauthorized` or `internal`
codes and safe messages without success data or resource disclosure.

## Durable invariant

For each store, topic and task at most one successor holds the current
fence. Compare V, R, directory binding, task membership, status, rights and
all stored identities again under the existing writer lock after reload.
Reject corrupt or partial records before deciding. Never refresh a stale
expectation internally. Preserve unrelated edits and all prior evidence.

* Takeover consumes the seal once. Allocate fresh distinct attempt, session
  and decision IDs. Record source, handover, hops plus one, maximum generation
  plus one, actor, placement and fence plus one. Move to In_Progress and
  running task state. Persist prepared and authorized with equal reservation
  and authorization times, active lease and no launch token. Use system
  `crypto.rand_bytes` for a fresh independent 32-byte credential. Return
  canonical unpadded base64url only after commit. Keep only its SHA-256
  verifier in private authority state. Compare all bytes. Never reuse the
  service bearer. Use host UTC milliseconds, TTL 300000 and heartbeat 15000.
  Require `0 < heartbeat < TTL` and checked `expiry = now + TTL`.
* A fresh beat or report requires the current unsuperseded binding, active
  lease, matching credential, running task and `now < expiry`. Only prepared
  with authorized or running with durable nodeStarted evidence is historical.
  This lane produces only the former. Reject unsupported pairs. Beat returns
  `fenced = false` and actual `max(expiry, now + TTL)`. Never shorten, revive,
  rotate, consume or change task revision, generation or fence. Advance V
  only for a changed image. Equality at expiry refuses both operations.
* Require a separately operator-confirmed terminal record for this exact
  placement, task revision, attempt, session and fence. Bind its snapshot
  digest and ordered deliverable IDs, lengths and content digests in the
  grant. Recompute from bounded inline report bytes. Never follow paths.
  Require exact coverage of the sealed requirements. Require the same
  root session, no parent, matching workflow, ordered times, unchanged prior
  execution identities and completed required steps with verified outputs.
  Reject omitted, duplicate, malformed, failed checkpoint, unresolved or
  foreign evidence. A caller's completed flag cannot establish completion.
  Support only completed with satisfied local requirements and clear guards
  as succeeded, accept and Done. Reject incomplete work without consumption.
  Historical cancelled, failed, needsDecision and policy-driven outcomes
  remain unavailable until their evidence and transitions are durable.
* Settlement records outcome, decision and immutable receipt once. Reconcile
  the attempt, set terminal phase, release the lease, clear its live verifier
  and supersede by the incremented task fence. Claim and settlement each
  advance V and R once and set edit version to new V. Check every increment,
  time sum, ID, length and wire conversion before publication. No wrapping.
* On retry require current outer grant and versions. Match the original
  actor, placement, source, task, generation, attempt, session, old fence,
  private verifier and original final lease expiry. Require unexpired time
  and SHA-256 of the canonical recursively key-sorted snapshot and ordered
  deliverables. Cross-check stored disposition, decision, outcome, successor
  fence and committed revision. Return the original disposition without
  evidence callbacks or writes. A racing settle with stale V fails. Retry
  through a new receipt-only grant. Missing or inconsistent receipt parts,
  alternate payloads and stale credentials fail closed. Never fall through
  from damaged terminal state to a fresh report.

## Ownership and publication

Keep typed decisions in pure `odin/taskattempt`. Borrow inputs for one call.
Import it from workboard for membership, revision and status integration.
Guard generic edits against bypass of enrolled rights. Preserve unrelated
operations. Extend the private workboard/store image with a bounded versioned
section. Preserve older readers' refusal of unknown versions and current
legacy and managed loads. Validate history on every reopen. Retain private
no-follow opens, ownership checks, image cap, exclusive stage, sync, rename
and directory sync. One image commits board and attempt together. No second
ledger. Preserve Hako SQLite where already used. No Turso or gitlink change.

Before rename any failure leaves committed bytes unchanged. After rename
surface indeterminate durability or lost reply and inspect fresh state.
Never undo a possible commit. Copy retained data with checked caller
allocation. Free partial candidates, snapshots and descriptors on all paths.
Wipe secret and request buffers after use. Keep tokens and verifiers out of
result records, logs, errors, traces and CLI reports. Only the private
authentication section retains retry verification material.

## Acceptance after approval

1. Prove the production comparisons in runnable pinned Lean over arbitrary
   bounded counters and time. Prove unique claim, strict expiry, monotone
   renewal, checked successor fences, unchanged refusal and single settlement
   with exact read-only retry. Treat identity, trusted evidence and atomic
   publication as premises. Compare executable boundary vectors with Odin.
   Require warning-free proofs without placeholders or new axioms. Delete
   a guard in isolation, require theorem failure and restore clean success.
2. Model two claimants, grants, source, revisions, clock, phase, lease,
   evidence, receipt and restart in Quint. Record init and each input.
   Require deterministic witnesses for every transition and denied guard.
   Replay inputs alone through public production decisions. Compare actual
   reasons, IDs, states, counters, expiry, disposition and write counts at
   every step. Compiling mutants dropping identity, revision, phase, fence,
   evidence or receipt checks, accepting expiry equality or shortening TTL
   must diverge on named witnesses. Restore and replay. Minimize genuine
   regressions under tests. Avoid reserved Quint names and group boolean RHS.
3. Drive pinned debug and `-o:speed` binaries from ordinary board creation
   through handoff, CLI takeover, heartbeat, completion and exact retry.
   Restart between calls. Also claim via an independent authenticated client.
   Independently reopen and decode durable state after every result. Race
   claims and identical and conflicting reports. Require one publication.
   Race another topic edit and retry with explicit refreshed V. Refuse stale
   R even with fresh V. Check old CLI and read routes against the same board.
4. Reproduce historical launch_lease, remote_handover, handover_boundary,
   handover_disk and takeover options cases within scope. Test wrong host,
   actor, token, source, session and fence, duplicate activation, expired
   beat, bad nested deliverables, changed report, incomplete receipt and
   failed write. Probe missing grant, mixed modes, invalid framing, variables,
   aliases, fragments, budgets and disconnect. Count zero unauthorized opens.
   Compare whole images and sentinels on refusal. Inject allocation and
   publication failures at every cut. Restore fixtures and prove success.
   Vary IDs, clocks and payloads independently to catch canned responses.
5. Require tracking allocator balance, bad-memory checks, external public
   consumers, negative private and wrong-ID probes with positive companions,
   direct imports and pinned deps.py transitive checks. Require host linkage
   to production decisions, store, session and vendor engine. Exclude host,
   transport, OS, provider and test imports from decisions. Keep fixtures,
   replay and oracles separate. Use int length arithmetic before size_t.

Add only `verify:task-attempts` in mise.toml and include it once in the test
aggregate. Retain all existing gates, ODIN flags, Sonnet 5.6 and pinned
prerequisites. Fail on missing tools, skipped probes or incomplete evidence.
Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for private runner scratch. Use a unique
checkout Raven run under `.raven` with separate build, trace, log and fixture
directories. Confine HOME, XDG, TMPDIR, TMP, TEMP and databases there for
tests. Use only synthetic inputs, ephemeral credentials, owned foreground
CLI children and loopback. No live services, user data or real workloads.
Clean only owned scratch. Preserve complete logs and final exit statuses.

Verification owns `git diff --check HEAD` and
`mise run --jobs 1 verify:task-attempts`. The coordinator owns integrated
`mise run test`. Report proof, model, native and process evidence separately.
Keep unverified cases open.
