# S5 local specialist delegation

The read-only design review approved this design. Sources are written. All
acceptance gates remain open until verification records their results.

## Authority and scope

One local drone is one leased task attempt. A specialist is a scoped name
bound to the assigned worker key. Neither becomes a MainBot. Trust the private
directory owner for first enrollment and the system clock for elapsed time.
Protect against stale clients, crashes, mixed stores and damaged images.
Hostile replacement of the complete trusted history is outside scope.

* Keep the exact generation host in `cmd/noko/generation_serve_darwin.odin`
  and its `servingadmission` controls unchanged. Its current generation lives
  in the host. Its ticket grants one runtime read only. Offline commands
  have no serving ticket. Reject generation overrides, service dispatch and
  remote grants. Never synthesize a current server from a CLI number, board
  generation or lease epoch. No new HTTP route or server write authority.
* Use `topics/store` for the actual instance binding and policy. Bind the
  private topic directory identity, MainBot ID and canonical topic to the
  board scope on first signed delegation. Require that same instance later.
  A board anchor, title or previous admission receipt cannot authorize work.
  Require current Active and exact policy revision for new work. Even a due
  snooze requires explicit topic resume. Reads and revocation remain possible
  under inactive policy with matching identity and current revision.
* Extend `topics/store` with a synchronous scoped read under its existing
  shared lock. Hold it through the board transaction. Acquire topic before
  board, reject directory aliasing and return Busy on contention. Check
  current policy under that lock without issuing a separate topic admission
  or changing activity. Never authorize from a completed unlocked get.
* Keep one signed log in `odin/workboard`. Extend its private `machine_step`,
  load replay and `handover_apply` together. Use `workboard/store.run_edit`
  for locked reload, validation and one atomic publication. Put the guarded
  entry in the store so direct callers cannot bypass policy. Keep topics
  importing workboard in one direction. Keep OS and flowrun out of the
  domain. Extend `workplan` for typed decisions and `workcli` for parsing,
  redaction and store composition. Route exact verbs before agent fallback.
  No second board, lease file, background worker or independent writer.
* Keep `odin/flowrun` out of the `workcli` source closure. `flowrun` imports
  `adapter` and `vendor/miko`, which `workcli` must not reach. `workcli` owns
  a typed Literal runner callback and `cmd/noko` implements it with `flowrun`.

## Operator contract

Use `noko specialist ACTION` for preview, delegate, renew, run, handover,
release, resume and retry. Use `noko drone ACTION` for list, status, monitor,
answer and cancel. Help must show the matching work review commands.
(Without `--store` and `--topics`, `drone list`, `status` and `cancel` show the
drones of `noko send`; see `noko-delegate-agents.md`.)
Require `--store BOARD --topics POLICY --bot B --topic topic:SLUG`.
Require `--task T --name NAME` except on list. Names are 1 to 32 lowercase
ASCII letters, digits or hyphens beginning with a letter. Use canonical
positive decimal u64 IDs. Reject repeats, unknowns, extra positionals,
overflow and conflicting action fields before IO.

For delegated tasks only, extend `noko work accept|reject|supersede|reopen`
with the same policy, bot and name flags and signed extension. Keep the
work grant and action ID. Supersede and reopen must acquire a fresh lease
against a newly checked snapshot. Reject stale policy on review. After
policy revision changes require explicit owner replacement before more work.

Reads take no grant. Preview takes `--worker HEX --reviewer HEX --ttl S`
and `--input TEXT`. Validate one nonempty workboard text up to 4096 bytes.
Use 1 to 600 whole seconds. Return eligibility, reasons, exact signing
fields, proposed operation and input digest. Create no files, claims,
events or receipts. Never run the operation. Status gives current fences,
phase, expiry, interruption reason, predecessor, evidence ID and next legal
actions. Monitor is one poll with `--attempt A --epoch E`. Check
binding before disclosing cancellation. Never renew on read. List only
this scope by ascending task ID with optional exact phase and exclusive
task cursor via `--phase PHASE` and `--after T`, at most 32 rows. Support text and `--json`. Omit input, payload,
findings, signatures and private paths from reports and errors.

Every edit needs `--profile local --target local --operation noko.GROUP.ACTION
--write --expected VERSION --request HEX --signature HEX`. Require exact
route agreement. Use a versioned canonical signed envelope up to 16 KiB
decoded and a 64-byte detached signature. Carry all action arguments there.
Publish the field order, byte encoding and offline signing example with
implementation. Never take a private key. Use exit 2 for usage, 1 for
refusal or uncertainty and 0 for successful reads and confirmed outcomes.

## Checked transitions

Sign the request ID, route, instance, bot, topic, policy revision, board
device, inode, nonce and version, task ID, revision, edit version, content
digest, owner, worker, reviewer, actor, name, assignment generation, attempt,
lease epoch, prior deadline, history head and snapshot digest. Encode absence
explicitly. Use the existing first assignment nonce rule. Bind the snapshot
to the typed input, exact operation version and ordered predecessor evidence.
For this slice treat incoming task links as prerequisites. Check the whole
bounded dependency graph. Require same-topic Done tasks with verified current
accepted delivery, producer, attempt and decision head. Reject missing,
cyclic, failed, superseded or unverified predecessors. Recompute before
execution and acceptance. A changed graph invalidates the old snapshot.

At most one current lease exists per task and per scoped name. No other
topic consumes that name. Check both indexes from validated history under
lock. Keep a high water epoch per scoped name after release. Never wrap
counters or deadlines. Sample trusted seconds under lock. Reject clock
failure or regression below committed time. Live means now strictly before
expiry. Compare every expected field before mutation. Never refresh a stale
request. Preserve the existing three distinct key checks and role checks.

| Action | Required signer and atomic outcome |
| --- | --- |
| delegate | Owner signs Assign for an unmanaged Todo Task. Refuse Proposed, Backlog, containers and other lanes. Allocate the existing generation and attempt, advance name epoch, save snapshot and enter leased In_Progress. |
| renew | Bound worker with live running lease extends to a strictly later deadline within the TTL bound from now. Retain attempt and epoch. |
| run | Live worker executes the pinned local operation once for this request and signs the expected result digest. Compare real bytes and seal through Deliver. Release the lease and enter Pending_Review in the same commit. |
| handover | Live worker seals a bounded typed question with ID and allowed choices against this head. Suspend the attempt and its caller. Retire execution rights. No fallthrough or child launch. |
| answer | Owner resolves that open question once with continue or stop. Stop cancels. Continue binds the answer to the snapshot and starts one fresh Supersede attempt and epoch if the name is free. |
| release | Live worker relinquishes execution and records confirmed interruption. Retain owner, snapshot and retired fences. No implicit retry. |
| resume | Owner uses Supersede only for an exact released or expired running attempt with intact snapshot and no committed output. Recheck current policy, free name and predecessor outcomes. Issue a fresh attempt, generation, epoch and TTL. |
| retry | Responsible worker signs Retry against the exact rejected attempt and finding. Require unchanged policy and snapshot, free name and fresh TTL. Advance generation, attempt and epoch. |
| cancel | Owner consumes the current unresolved running, suspended, interrupted or pending head once. Enter Cancelled and revoke all continuation and review rights. |
| review | Preserve work accept and reject with designated independent reviewer and exact verified delivery. Accept alone closes Done. Reject records the finding and returns Todo. |

Use signed history extensions for suspension, interruption and cancellation.
Project suspension as Waiting_User and interruption as Blocked. Expiry alone
is a read projection until fenced. Route delegated retry after rejection
through the existing worker Retry checks with fresh lease and finding ID.
Require the extended signed scope for delegated ownership changes and
review. Owner Supersede must retire the old lease atomically. Never allow
bare Deliver, Retry, Reopen, status or legacy requests to bypass these
guards. Keep old signatures, transitions and CLI semantics for unrelated
tasks. No action can consume the same head twice.

Use the existing `flowrun.run` path with one admitted Literal node for
the typed text, one step, finite deadline, no agent grant or launch hook.
`workcli` declares the runner callback type using only core types. It takes
a host context, borrowed input text and a caller-owned 4096-byte output
buffer. It returns the output length and a closed status. It retains neither
slice. `cmd/noko` passes its implementation into the specialist entry point.
The entry rejects a missing callback before any store IO or effect.
The implementation builds the fixed plan from typed data with a JSON string
encoder, compiles it with `flowrun.plan_compile`, runs it and releases the
plan and result before return. A failed or oversized result publishes
nothing. Never interpolate unescaped source or accept a plan, nested
workflow, model, executable, environment, tracker, mesh peer or provider.
Unit tests may inject a counting fake. Process acceptance uses the shipped
callback. Check the locked claim before execution and time again before
sealing. The only externally visible effect is board publication. Lost
compute before commit may repeat. Never promise exactly once computation.
Loss of contact alone proves neither release nor completion.

## Durability and ownership

Extend the board codec with a distinct version on first delegation. Preserve
legacy bytes until upgrade and retain extensions across ordinary edits.
Replay signed records to derive leases, receipts and phases. Check lengths,
counts, signatures, chain, references and evidence bytes before use.
Keep MAX_HISTORY, MAX_ROWS and MAX_IMAGE limits. Advance board version
and task revision once per accepted edit and set edit version accordingly.
Preserve unrelated rows. Refusal leaves the image unchanged.

After verifying scope and signature, look up the scoped request ID before
freshness checks. Exact repeats return the original receipt with no new
rights or execution. Changed bytes conflict. Competing requests lose on
the committed head. Before publication discard failed candidates. After
rename or lost acknowledgement report Indeterminate until locked reload
and durability barriers establish the exact receipt or intact prior state.
Block adoption on ambiguous, missing or corrupt evidence. Never repair
silently. Borrow argv, lock views and replay inputs for one call. Copy
retained bytes with the board allocator. Release candidates, results,
snapshots and descriptors in reverse order on every exit.

## Acceptance after approval

1. Run real checked debug and `-o:speed` binaries in separate foreground
   processes per command. Create actual topic policy, board, tasks, links
   and signed histories via public paths with synthetic keys. Reopen and
   independently inspect versions, receipts, evidence and untouched rows.
   Compare preview trees byte for byte and count zero dispatches. Exercise
   all actions, both review outcomes and retry. Confirm exact Literal output.
   Check root registry, narrow help, examples, effects, grants, offline
   limits and actual routing in the independent discovery oracle. Preserve
   prior entries, output bounds and service generation behavior.
2. Port a5e62e1 specialist lease takeover at equality, stale renew and
   release, reservation rollback on snapshot failure, monitor rebinding,
   wrong binding before cancellation and refusal to reopen started work
   with evidence. Adapt cli_drone topic filters, status JSON, ambiguous
   answer, lost host and single approval. Test same names across topics,
   wrong bot, copied store, paused policy, draft, broken link and replaced
   predecessor. Vary each fence alone with otherwise valid signatures.
3. Exercise RC2 and RC4 through RC7 locally. Race two claims, answer versus
   cancel, renew versus takeover, late delivery versus supersession and
   review versus cancellation. Force both orders with bounded barriers.
   Pause policy between preview and commit. Cut before and after snapshot
   fencing, computation, rename and acknowledgement. Restart and retry twice.
   Require one durable winner, visible loser, no duplicate delivery and no
   continuation after cancellation. Check exact limits and one over, bad
   clocks, unsafe paths, full history, damaged images and allocation failure.
4. Run pinned Lean beside workboard. Define live matching independently.
   Prove successful worker publication implies exact scope, owner, name,
   version, attempt, epoch, unexpired deadline and snapshot equality.
   Prove advancing the epoch excludes the old claim. Include an executable
   positive witness and audit axioms. Reject proof holes. Compare concrete
   theorem vectors with the public production transition. Native checks
   own persistence, signature verification, clocks and memory.
5. Check bounded Quint from init with two scopes and contenders. Record
   every operation and input. Assert exclusive ownership, unchanged refusal
   and single resolution. Require deterministic ITF witnesses for success,
   expiry, interrupted adoption, stale binding, policy drift, cancellation,
   replay and review. Replay decoded inputs only through public production
   decisions from an external package. Compare every step including reason,
   phase, fences, receipt, evidence and execution count. Require specific
   divergences for ignored name, epoch, snapshot or owner, inclusive expiry,
   double answer and duplicate effect mutants. Build failure cannot count.
   Retain seeds and shrink confirmed regressions into tests.
6. Check positive external consumers and negative private helper and typed
   ID imports. Use the pinned dependency helper to forbid store, CLI,
   flowrun and provider imports in workboard and workplan. Require
   `workboard/store` and `topics/store` in `workcli`. Forbid `odin/flowrun`,
   `odin/adapter` and `vendor/miko` there. Require `odin/workcli` and
   `odin/flowrun` in `cmd/noko`. Keep the existing `deps-workcli` rules
   unchanged. Run fatal bad-memory and leak checks in both modes, including
   partial allocation and overwritten borrowed data.

## Integration handoff

After approval add `verify:topic-delegation` in mise.toml and the test
aggregate. Preserve independent gates, pins and gitlinks. Fail closed on
missing tools, checks, witnesses or incomplete logs. Resolve
`root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use
`mktemp -d "$root/run.XXXXXXXX"` for private HOME, TMPDIR, TMP, TEMP and
synthetic fixtures. Separate per-run builds and traces under .raven.
Clean only owned scratch. No real user data, secrets, UI, network or
external services. Bound and join every child.

The verification node owns these commands once and records final exit
status and complete log path for each.

```sh
git diff --check HEAD
mise run --jobs 1 verify:topic-delegation ::: verify:discovery
```

The coordinator owns `mise run test` on integrated sources. No build,
proof, test or approval is claimed by this design.

## Signed envelope

Integers are little endian and `u64` unless stated. A text is a `u32` length
then its bytes. A name or topic is a `u8` length then its bytes. Keys and
digests are 32 bytes. The Ed25519 signature covers exactly these bytes in this
order.

1. Magic `NKWHREQ2`, action `u8`, topic, task, actor key.
2. Nonce of 16 bytes, board device, inode, version, task revision.
3. Content digest, generation, attempt, history head.
4. Worker key, reviewer key, finding sequence, evidence reference.
5. Payload text, finding text.
6. Route `u8`, request id of 16 bytes, bot, topic device, topic inode,
   policy revision, edit version, owner key, name.
7. Lease epoch, prior deadline, new deadline, snapshot digest, question id.
8. Choices `u8` where 2 is continue and 4 is stop. Choice `u8` where 0 is
   none, 1 is continue and 2 is stop.

Action codes are 1 assign, 2 deliver, 3 reject, 4 retry, 5 supersede,
6 accept, 7 reopen, 8 renew, 9 suspend, 10 answer, 11 release and 12 cancel.
Route codes run from 1 in the order delegate, renew, run, handover, release,
resume, retry, answer, cancel, accept, reject, supersede, reopen.

## Offline signing example

`tests/topicdelegation/forge` is the example signer. It uses synthetic seeds
and is not a key tool for real use. Build it and print its public keys.

```sh
odin build tests/topicdelegation/forge -out:"$run/forge"
"$run/forge" keys
```

Run `noko specialist preview ... --json` with the first key as owner. Copy its
fields into `forge sign 1 route=delegate id=1 topic=topic:alpha ...`. The
command prints the request hex and then the signature hex. Pass them to
`noko specialist delegate` as `--request` and `--signature`. The complete field
mapping is `World.envelope` in `tests/topicdelegation/check.py`.

## Integration notes

* The board image magic becomes `NKWB0003` after the first delegation. An older
  binary cannot read that board.
* `workboard/store` now imports `topics/store`. Gates that copy a source
  subset for mutants must also copy `odin/topics`.
* The operator registry gains `noko.specialist` and `noko.drone` after all
  earlier entries, at installed indices 113 and 114 of
  [the integration design](noko-operator-115.md). `specialist` and `drone` are
  reserved service names.
* Remote workers, remote grants, providers, models, serving tickets and
  generation overrides are not supported.

## Acceptance coverage still open

The written tests do not yet cover these planned items.

* Races forced by process barriers inside the critical section. The race cases
  start contenders together and leave the order to the scheduler. Both orders
  are also forced one after another.
* Allocation failure for delegated records.
* A damaged trusted commit second in the last entry. It is not signed, so the
  tests damage signatures, length and schema instead.
* The full list of historical a5e62e1 and cli_drone cases.

`tests/topicdelegation/cuts` drives the guarded store entry with publication
cuts, runner faults and clock faults. It uses only the public store API.
