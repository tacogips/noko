# Local instruction inbox

Design review approved this plan. The implementation is in the tree. Its gate
has not run yet. See the implementation notes at the end.

## Scope and command

Port the task branch of Rust `Cli.send.invoke` at
`a5e62e1aa6e2420f1a24de437dcba95ebf516340`. Preserve the eight follow-up
limit, stable dispatch identity, host-owned claim and conditional finish.
Use the native signed delegation contract in [S5](noko-topic-delegation.md).
One send consumes one authorized Run on an existing leased task. The owner
must first delegate the exact instruction. Send cannot mint an assignment,
sign for a worker or accept its own delivery.

```text
noko send TEXT --host DIR [--topic SLUG] [--workflow ID] [--working-dir DIR]
    [--local | --node ENV] [--after ID]... [--detach | --immediate]
    [--output text|json|jsonl]
noko send --resume ID --host DIR [--output text|json|jsonl]
noko send --status ID --host DIR [--output text|json|jsonl]
```

Without `--host`, `--resume` or `--status`, `noko send` gives the text to a real
agent instead (`noko-delegate-agents.md`).

* Add one exact `send` branch in `odin/cmd/noko/main.odin` before fallback.
  Preserve every previous route line in order. Keep help and bad arguments
  local. Reject missing or extra words, flag-shaped instructions, invalid
  workboard text outside 1 to 4096 bytes, unknown flags including `--bot`,
  repeated singletons, empty values, conflicting modes or placements,
  malformed IDs, a ninth dependency and invalid formats before store IO.
  Usage exits 2. Runtime refusal or uncertainty exits 1. Success exits 0.
* Require an explicit private Darwin host directory. Define a bounded,
  versioned, closed local enrollment record per authorized request there.
  Require owner consent over the complete binding below and a separately
  worker-signed S5 Run envelope. Verify against current board keys. Publish
  the exact encoding, limits and offline provisioning example before release.
  Accept no signing key. Select exactly one matching authorization. Refuse
  zero, multiple, expired, revoked or malformed candidates. Never search
  HOME, infer a host from text or treat a path as consent.
* Bind host identity and enrollment revision, board and topic store identities,
  bot, canonical topic, directory identity, operation version, permitted mode,
  placement, ordered dependencies, instruction bytes and signed Run identity.
  Normalize slug or `topic:slug` once. Omission uses the unique enrolled scope.
  Require an existing absolute working directory equal to the enrolled one
  or use that directory by default. Pin handles and recheck identity. Reject
  traversal, links, aliases between stores, unsafe ownership or permissions
  and replacement. Never change process cwd. Literal uses cwd as scope only.
* Auto requires an explicit local default. Local requires a local grant.
  Every node pin requires remote placement, even a node named local. Refuse
  it as unavailable. Support only the enrolled `delegated` Literal workflow.
  No shell, source interpolation, provider, child job or external sink.
* Use a stable UUIDv7 drone ID per authorization mapped uniquely to board,
  task, generation, attempt and epoch. Resolve each follow-up in argv order.
  Require distinct same-scope predecessors matching the signed incoming
  snapshot in order with current verified Done evidence. Reject self, cycle,
  missing, pending, failed, replaced or cross-topic evidence. Never sort,
  truncate, infer or silently wait for a different predecessor.

Ordinary send commits intake then consumes that ID synchronously. Detached
send requires a persistent enrolled host with durable resume permission.
Return after intake with no invocation. A later foreground process runs
`--resume` using stored input alone. No daemon is implied. Immediate is an
explicit local extension. Require a free consumer and ready work before
intake, then run inline through the same durable path. Never silently queue
on contention. Status reads one committed outcome without running anything.
Resume and status accept no replacement arguments.

## Owners and checked transitions

* `odin/instruction` owns bounded values and pure admission, claim and
  settlement decisions. Keep IO, transport, Hako and test data outside.
  `odin/instruction/store` owns the private Hako SQLite schema, constraints,
  transactions and validated read projection. Follow placementstore linkage.
  Keep handles and schema helpers private. No Turso or second work journal.
* `odin/sendcli` parses and renders around a public typed submit, resume
  and inspect boundary. Compose store and policy adapters there. Pass the
  existing `specialist_runner` from main through the workcli Literal callback.
  Keep flowrun and Miko out of parser and store imports. Do not repurpose
  workerhost classification, serving tickets or agent fallback.
* Keep topic facts in `topics/store` and signed history in `workboard/store`.
  Factor only the locked checks needed for intake and a guarded Run through
  the existing delegation path. Never call a private cross-package helper.
  Borrow argv, callbacks and result buffers for one call. Copy retained bytes
  before release. Use the caller allocator and explicit release for owned
  views. Return zero owners on failure. Bound lengths and counters before
  conversion or increment. Close statements, locks and handles on every exit.

Trust the private directory owner and clock as in S5. Whole-history rollback
by that owner is outside scope. Serialize enrollment changes and consumption
under a private host lock. Acquire host, topic, board, then SQLite in that
order. Fail busy without lock inversion. Hold topic and board guards through
each dependent commit. Never retain a SQLite transaction across computation.

1. Under lock reload Active policy, exact revision, grants, consent and
   current signed board. Check S5 signer, version, history head, task,
   snapshot, worker, lease and dependencies. Compare supplied bytes with
   the actual delegated input and signed expected Literal payload. Require
   trusted nonregressing time strictly before expiry. Reject unsupported
   budgets. A due snooze still needs explicit resume.
2. In one immediate transaction insert the immutable request, unique Run
   key, ordered edges with positions, task binding and Pending receipt.
   Commit all or none. Use the signed request identity for idempotency.
   Exact repeats return the existing projection after disclosure checks.
   Changed fields under that key conflict. Formatting is outside identity.
   Never create a second drone on retry. A lost commit acknowledgement
   requires reopen and exact reconciliation before reporting success.
3. Claim Pending by conditional update with a fresh owner and increasing
   fence. Require one changed row. Recheck all live facts under the S5
   guards before execution. Only a proven abandoned pre-start claim can
   return to Pending. Age alone proves nothing. Persist Started with the
   same owner and fence before entering the runner. Only the winner of
   that transition may invoke. Reject stale finish and double consumption.
4. Run the existing one-step flowrun Literal on the persisted task input.
   Check actual length, bytes, digest and seal time through S5. Publish
   Deliver once. Record Completed in SQLite only after a durable matching
   board receipt, with evidence reference and digest. This completes local
   execution. The task remains Pending_Review until independent acceptance.
   A fresh reader must verify the signed delivery and exact attempt.
5. SQLite and the board have separate commits. After a crash in Started,
   reconcile an exact signed delivery through the board durability barrier
   without invoking again. Missing, conflicting or uncertain evidence blocks
   automatic retry. Report indeterminate and require existing owner recovery.
   Even a crash just before invocation can leave this gap. Never manufacture
   completion or promise exactly-once computation across arbitrary failures.
6. Precommit refusal rolls back without a runnable row or new lease. After
   intake, record definitive denial, failure or cancellation as a fenced
   terminal outcome. Preserve evidence on uncertain writes. Observe signed
   drone cancellation and caller interruption before start and before seal.
   A committed delivery wins a late interrupt. Never undo unrelated work,
   release another owner's lease or revive cancelled work on grant restoration.

## Disclosure and limits

Recheck current scope, consent, policy and evidence before exposing a result.
Default text writes only authorized completed bytes to stdout. Send drone
and progress diagnostics to stderr. Detached text lists `bot_id`, `topic`,
`drone_id`, `placement_node` in that order. Detached JSON uses those keys.
Completed JSON carries `drone_id` and `output`. Sort object keys recursively.
Emit one LF per JSON record. JSONL uses routing with data, progress with
drone ID and state, output with body, then completed with drone ID. Emit
one detached frame with data for detach. Status reports ID and state only.
Use one typed error frame with a safe message for JSONL runtime failure.
Never print partial output, raw errors, private paths, requests or signatures.
Literal may echo input only as the authorized verified result.

Remote nodes need a placement backend. Arbitrary workflows, automatic task
creation, research threads, interactive approvals and escalation need other
execution or consent owners. Refuse them explicitly. No AI routing beyond
the existing Miko adapter. No legacy database import or background polling.

## Acceptance plan

* Prove in warning-free Lean that start succeeds iff the claim is current,
  owner and fence match, the full binding and ordered evidence agree,
  policy and consent allow execution, cancellation is absent and
  `last_time <= now < deadline`. Prove a second start impossible without
  a new authorization. Run the theorem and compare the production predicate
  at equality, adjacent times, zero, maximum and reordered equal-length lists.
  No placeholders or new axioms. Durability remains a process test.
* Model intake, conflict, claim loss, start, revoke, pause, cancel, seal,
  crash, reconcile and stale finish in Quint. Record operation and inputs.
  Check unique binding, at most one start, no completion without evidence
  and unchanged protected state on refusal. Require deterministic witnesses
  for success and each refusal. Replay init and every step through public
  production decisions using inputs alone. Compare all state, effects,
  counts and reasons. Reject mutants dropping order, fence, expiry equality,
  cancellation or the Started guard. Retain seed and minimize divergences.
* Run the shipped pinned CLI in debug and `-o:speed`. Use fresh synthetic
  signed tasks and varying text including quotes, Unicode and newlines.
  Compare exact streams, exits and nested key order. Exercise all modes,
  missing persistent host, host loss before receipt, conflicting flags in
  both orders, ineligible pins, wrong cwd, unknown workflow, obsolete bot,
  zero, eight and nine dependencies, malformed IDs and reversed edges.
* Exit the detached producer. Resume from a separate process. Race consumers,
  reopen and repeat. Independently inspect SQLite and signed board evidence
  against the supplied bytes and task. Count actual runner entries at the
  public callback boundary. Check the real binary publishes one delivery.
  Inject failure between inserts, at claim, after start and between commits.
  Probe stale and ambiguous rows, corrupt evidence, wrong owner, paused
  topics, changed grants, denied consent, expiry, cancellation, runner
  failure and output substitution. Check refusal cleanup, sentinel absence
  on both streams, restoration with fresh authority and unchanged prior data.
* Compile independent public consumers and negative private imports. Check
  transitive imports, hardcoded fixture answers, allocation failure, leaks,
  old route line order and existing delegation regressions. Preserve ODIN
  flags, Sonnet 5.6, dependencies, existing proofs and every previous gate.
* Resolve the build root per AGENTS before HOME changes. Use private run
  directories for tool temp and private checkout `.raven` runs for fixture
  HOME, XDG, databases, scratch, binaries and traces in separate paths.
  Clean only fixture-owned paths. No symlink roots, broad globs, live users,
  secrets, network, UI, external services or detached processes.

Add only `verify:instruction-inbox` to the mise test aggregate. Fail closed
on missing pinned prerequisites or incomplete evidence. Verification owns
the following foreground commands and records full log paths and exit codes.
The coordinator runs `mise run test` on integration.

```sh
git diff --check HEAD
mise exec -- odin check odin/cmd/noko -thread-count:1 -no-entry-point -vet
mise run --jobs 1 verify:instruction-inbox ::: verify:topic-delegation
```

## Implementation notes

The packages are `odin/instruction`, `odin/instruction/store` and
`odin/sendcli`. `odin/cmd/noko/main.odin` has one new `send` branch. The only
change to another owner is `locked_state` in
`odin/workboard/store/delegation_darwin.odin`. It reads the board under the
writer lock and publishes nothing. Execution uses the unchanged
`delegation_apply` Run route and the existing `specialist_runner`.

### Enrollment record

A host directory is owner only with mode 0700. Records are files with mode 0600
named `grant-00.nks` to `grant-31.nks`. The inbox is `inbox.db` in the same
directory. A record is at most 32768 bytes. Integers are little endian. A blob
is a u32 length followed by its bytes. The order is fixed.

```text
"NKSEND01", u64 revision, u8 revoked, u64 expires
u64 host device, host inode, board device, board inode
u64 topics device, topics inode, work device, work inode, bot
blob topic, blob operation, u8 modes, u8 placement, 16 bytes drone
u64 task, generation, attempt, epoch
u8 dependency count, 16 bytes per dependency
blob board path, blob topics path, blob work path
blob instruction, blob run envelope, 64 bytes worker signature
64 bytes owner Ed25519 signature of all preceding bytes
```

Mode bits from zero are ordinary, detach, immediate and resume. Placement bits
from zero are local and default. The operation is `noko.literal.v1`. Paths are
at most 900 bytes. The instruction is at most 4096 bytes. The envelope is at
most 16384 bytes. Expiry is in trusted seconds.

### Offline provisioning example

`tests/instruction/enroll/main.odin` is the example signer. It uses synthetic
seeds. The product reads no key.

1. Delegate the task with the exact instruction through `noko specialist`.
2. Read the current fences with `noko drone status --json`.
3. Have the worker sign a Run envelope whose payload is the instruction.
4. Have the owner sign a record over the fields above.
5. Write it to a free slot while no `noko send` is running.

`World.authorize` in `tests/instruction/check.py` performs these steps.

### Behavior to know when integrating

* A signed Run names one board version. Any later board edit makes a pending
  row stale, including an edit to another task. Sign each Run after the previous
  one has finished.
* One board lease maps to one drone. Fresh authority after a denial needs a new
  lease.
* Output and status require the signed topic revision. A rename or pause hides
  an earlier result.
* `--resume` records a denial when the record is gone, changed, revoked or
  expired. `--status` changes no row.
* A row started without a durable delivery stays indeterminate. Owner recovery
  on the board is required.

### Not supported

Remote nodes need a placement backend. Other workflows, task creation, research
threads, approvals and escalation need other execution or consent owners. They
are refused. There is no daemon.

### Coverage gaps

Allocation failure is injected only at the first allocation of a send. Later
allocation sites have no injection. The dependency cycle and cross topic cases
alter the stored predecessor row because no command can create those rows.
Targets other than Darwin refuse the command.
