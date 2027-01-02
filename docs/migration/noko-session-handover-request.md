# Local session handover request

First design. Implementation requires explicit approval from read-only design review.
The operation records a future transfer. Success means one committed pending request.
It never delivers evidence, advances a task phase, signals a process or grants rights.

## Command and compatibility

Keep the sole `session` hook in `odin/cmd/noko/main.odin`. Inside that block
add one line before the `runhost.session_main` call. It matches exact
`args[2] == "handover"` and passes `args[3:]` to
`sessionhandover.process_main`. This follows the nested `work serve` branch.
Do not change `odin/runhost`. Keep every existing route line in order. Leave
the operator tables alone.

At `a5e62e1`, `src/commands/session/inspect.rs` takes a positional session,
checks the optional task and prints the serialized request. The local session
store opens one configured database. The workstore in `workstore/request.rs`
selects a running attempt by task and returns the first pending record on replay.
Selecting the newest attempt can cross sessions. Require exact identity throughout.

* Parse `noko session handover SESSION` with one canonical run ID. Accept
  separated and attached values. Check `--task` for equality only. Default
  absent `--reason` to `manual`. Keep bounded UTF-8 data intact.
* Collect repeated `--sink` in argument order. Accept `git-ref` as `gitRef`.
  Persist and emit unique kinds in historical order `command`, `file`,
  `gitRef`, `store`. Omission gives an empty array. All are inert intent.
  Refuse execution, destinations, immediate mode and custom `--principal`.
* Use compact JSON plus newline by default and for `--output json`. Emit
  `requestId`, `taskId`, `attemptId`, `reason`, `immediate` false, `target` null,
  `sinks` and `requestedAt` in that order. Use string IDs and UTC RFC3339.
  Omit `authoredEnvelope`. Add explicit `--output text` for a single pending
  summary with the same values and escaped strings. Rust printed JSON alone.
* For this local backend use `--scope local` by default. Resolve relative
  store selection against `--working-dir` or the invocation directory without
  changing process cwd. Require explicit `--store` and `--topic` as on work.
  Never search home or fall back to another board. Refuse unsupported scopes
  and backends.
* Require one explicit `--run-store DIR` for the run root that holds the
  session. It is an Odin authority extension with no default. Resolve it like
  `--store`. Join a relative value lexically to the absolute base. Refuse `.`
  and `..` components. Walk every component with directory and `O_NOFOLLOW`
  opens. Require the opened device and inode to equal the pin in the board
  binding. `runstore.acquire_existing` rechecks that identity and creates no
  lock file. A path string is never stored or trusted as identity.
* Require the local work grant with `--profile local --target local --write`,
  `--operation noko.session.handover`, `--expected`, `--request` and `--signature`.
  These are Odin authority extensions. Help and usage perform no IO on stores.
  Unknown options, duplicate scalars, extra operands, malformed or missing
  values exit 2. Denial and IO failure exit 1. Use bounded fixed stderr reasons.
  Keep failure stdout empty before emission. Never echo inputs, paths, payloads,
  signatures or backend errors. Exit 0 only after complete output.

## Ownership and transaction

Add one small package `odin/sessionhandover` above both stores. It owns the
command parsing, rendering, private directory walks and two-store ordering.
It also owns the public bind, request, withdrawal and pending lookup calls.
It may import `workboard`, `workboard/store`, `workplan`, `runstore` and
`runstate`. It must not import `runhost`, `workcli` or `operator`. Only
`odin/cmd/noko` and test consumers import it.

Keep typed inputs in `workplan`. Keep pure decisions and signed record
validation in `workboard`. Keep publication in `workboard/store`. Neither
`workboard` nor `workboard/store` imports `runstore`, `runstate` or `runhost`.
`workboard` defines a plain run facts value. It holds root device and inode,
run ID, definition and policy digests, revision, head digest and terminal
state. The coordinator fills it from `runstore.inspect` while it holds the run
lock. The store compares it with the binding and signed intent under the board
writer lock. The store cannot verify these facts by itself. A direct importer
could assert false facts but still needs a valid owner signature. The shipped
product reaches these store writes only through the coordinator. Check that.

Existing `workcli`, `runhost` and dependency gates stay unchanged. The new
directory walk is local to the coordinator. Do not export private `workcli`
helpers. Keep process and transport out of the decision. Borrow argv and wire
buffers through the call. Copy retained fields. Return caller-owned snapshots
with explicit cleanup. Close handles on all paths. Check allocation, length
and counter bounds before conversion or mutation.

1. Start with shipped work create, Todo and signed assign. Existing attempts
   lack a session binding. Add a public owner-signed bind operation through
   `sessionhandover` for an active managed attempt. Use a real committed
   running session from `runstore`. The caller supplies the run root
   directory and the run ID with its definition and policy digests.
   `runstore.inspect` must match that whole identity. Pin the private root
   identity, run ID and immutable header identity. Reject invented IDs,
   rebinding, duplicate sessions or attempts and ambiguous histories.
   Expose read-only signing inputs through the owner. No CLI signing or keys.
2. Use distinct versioned canonical signed records for bind, request and
   explicit withdrawal. Require the enrolled task owner. Cover action, scope,
   board and run root device and inode, nonce, topic, task, content, board version,
   task revision and edit version, history head, generation, attempt, session
   identity and run revision. Bind request reason and canonical sinks or the
   exact withdrawal ID. Match all supplied arguments. Verify detached signatures
   inside the owner. Preserve existing signed bytes, validation and grants.
3. Read the board and resolve exactly one binding across it before filtering
   by task. Release that read. The binding names the expected run identity.
   Open `--run-store` and acquire the existing run ownership lock. Then take
   the board writer lock. Resolve the binding again and require it unchanged.
   Inspect the run and compare the facts under both locks. Hold both through
   publication. An executing run holds its own lock and is refused as busy. Refuse busy, unconfirmed, recovery-only,
   cancelled or terminal runs, expired rights and any noncurrent attempt.
   Support ordinary active assignments first. Refuse delegated attempts until
   their full lease and policy checks are available. Never refresh stale inputs.
4. With valid authority and current fences, return an existing consistent
   pending record unchanged even for different proposed reasons or sinks.
   Otherwise allocate a fresh unique `handover-request-` ID and UTC time once.
   Bind both to the signed intent through the validated owner record, using
   a digest of the signed intent for the suffix. Reject collisions. Store
   binding and request history in a bounded versioned board image extension.
   Validate links, uniqueness and signed historical fences on every load.
   Old images have no bindings. Never accept a damaged extension as empty.
5. Each new owner edit advances board version once. Preserve task revision,
   work history, attempt, cancellation flags and unrelated rows. Replay with
   the original signed bytes after a lost response may return only that exact
   still-current receipt after verifying its original fences and signature.
   This read allocates nothing and cannot authorize another write. Other stale
   writers fail and may inspect or submit fresh authorization.
6. Signed withdrawal retires the exact pending ID atomically. Keep a tombstone
   against replay. On failure, cancellation or replacement, derive retirement
   from durable run and attempt history on every admission and pending read.
   The coordinator takes the same two locks for these reads.
   Never revive a retired generation. Do not promise atomic writes across two
   stores. Only the board changes. A missing or unverifiable run fails closed.
   Expose read-only pending lookup by session through `sessionhandover`. It
   takes both directories explicitly.
   Distinguish valid absence from corruption. Never consume on inspection.

Use the existing private directory checks, lock, exclusive stage, sync, rename
and directory durability protocol. Refusal before publication preserves the old
image. After rename report uncertain durability on error. Reopen before retry.
Lost output cannot undo commit. Never adopt a stray stage. No parallel request
database. Historical configured SQLite interoperability requires a separate
Hako backend. No Turso. Runtime consumption, immediate cancellation, external
delivery and remote scopes remain unsupported and must refuse explicitly.

## Acceptance before release

* Prove in runnable warning-free Lean that creation requires exactly one
  binding, optional task equality, equal expected and actual identity and
  revision fields, active state, authority and zero pending records. Prove
  mismatch refusal, replay preservation and at most one pending after each
  transition including retirement. Model original receipt replay separately.
  Use actual comparisons and checked successor bounds. Run boundary examples.
  No placeholders or new axioms. Signature validity and durable IO are premises.
* Model bind, two racing writers, stale snapshots, stage, crash, publish,
  lost reply, reopen, replay, withdrawal, cancellation and supersession in
  Quint. Track committed and staged records, fences, decisions and effects.
  Check deterministic success and refusal witnesses. Replay init and every
  decoded action through production Odin decisions. Compare all observables.
  Reject mutants dropping session, multiplicity, revision or cancellation
  checks, replacing the first receipt or exposing a stage. Retain seeds and
  minimize genuine failing traces under tests. Models cannot certify disk IO.
* Run pinned debug and `-o:speed` shipped binaries with unchanged build flags.
  Use synthetic offline runs and detached fixture signatures outside product
  code. Bind through the public owner. Request through CLI, close everything,
  then reopen in an independent executable importing `sessionhandover`. Compare all fields,
  versions and unaffected signed history. Vary IDs, roots, reasons and order.
  Check default output, text, JSON, escaping, aliases and empty sinks.
  Regress `store file store` yielding `file store`, changed-input replay
  returning the first receipt and deferred admission leaving cancellation clear.
* Exercise two tasks with different sessions, swapped task assertions, an old
  session with a newer attempt, duplicate bindings, inconsistent pending data,
  forged signatures, stale revisions, withdrawal and cancellation on both
  sides of commit. Race independent processes from one version. Require one
  publication and one stable winner after reopen. Probe all seven publication
  cuts, process loss and broken output. Verify old or complete new state only.
* Probe read-only, missing, foreign, copied, linked and replaced roots, bad
  grants, principal, scope, working directory, bounds and hostile data strings.
  Assert scrubbed errors, unchanged snapshots and no sink effects. Restore
  fixture state and repeat a valid operation. Check allocator failures, leaks,
  public imports, forbidden private access and dependency direction. Require
  `sessionhandover` to reach both stores and forbid `runhost`, `workcli` and
  `operator` there. Forbid `runstore`, `runstate` and `runhost` from both
  workboard packages. Probe a missing, wrong, relative and replaced
  `--run-store`. Reject
  product fixture literals, answer tables and disconnected dispatch.
* Keep all synthetic data, HOME, XDG, temp paths and logs in an isolated
  private Raven run following AGENTS. Resolve the configured root before HOME
  changes. Separate builds, traces and scratch. Clean only owned artifacts.
  No real credentials, user data, UI, network, providers or services.

## Integration

Append only `verify:session-handover` to the existing mise test aggregate.
Add its release task without changing prior definitions, pins, Sonnet 5.6,
gitlinks or proofs. Fail on missing prerequisites. Preserve deterministic
reports with complete log paths and terminal statuses. Verification owns
the following foreground checks. The coordinator owns integrated `mise run test`.

```sh
git diff --check HEAD
mise exec -- odin check odin/cmd/noko -thread-count:1 -no-entry-point -vet
mise run --jobs 1 verify:session-handover ::: verify:work-handover
```

No checks or approval are claimed by this design.

## Implementation notes

The owner is `odin/sessionhandover`. Signed records live in
`odin/workboard/session.odin`. The store write is
`odin/workboard/store/session_darwin.odin`.

* A board with a session record used image magic `NKWB0004` in the unpublished
  draft. The final format is `NKWB0005`, or `NKWB0006` with attempts, as set
  in [the board image mapping](noko-board-state-integration.md). Older
  binaries refuse that image. Older images load unchanged.
* The identifier suffix is 16 bytes of the SHA-256 of the signed intent.
* A run with a `pending` journal stage is refused as unconfirmed. A run with a
  `cancel` marker counts as cancelled.
* A session ID bound under two run roots is refused as ambiguous.
* Each session and each attempt binds once. A replaced attempt needs a new
  session.
* Binding, withdrawal and pending lookup are public library calls. The command
  line only requests.
* Process crash tests kill the real binary. Publication cuts use the store test
  control and do not simulate power loss.
* The model covers one bound task and one session. It does not model ambiguity
  or a second task. The consumer covers those.

Delegated attempts, runtime consumption, immediate cancellation, sink delivery,
remote scopes and the historical configured SQLite store stay unsupported.
