# R6 signed work control

First design. Implementation waits for explicit approval from independent
read-only design review. No checks have run for this proposal.
Preserve [workList](noko-graphql-work.md), [local handover](noko-work-handover.md)
and [runtime transport](graphql-runtime.md).

## One local grant

Add this exact Darwin launch form under the existing work serve route.

```text
noko work serve --store ROOT --topic TOPIC --write-once --profile local --target local --operation noko.work.ACTION --write --task ID --caller KEY --expected V --if-revision R --entry E --ttl SECONDS
```

Require all operands in order. Reuse CLI path, topic, task and grant rules.
Use canonical positive decimal u64 counters with room for one increment.
KEY is the caller's public key. E is workboard.entry_id of the exact
offline request and detached signature. Both are 64 lowercase hex digits.
The launcher independently pins this proof, including all action arguments.
Reject unknown actions, repeats, mixed modes and invalid tails with exit 2
before stdin, bind or store access. Document via standalone
`noko work serve --write-once --help`. Keep ordinary `--once`, help bytes,
registry order, discovery and all other routes unchanged.

Freeze the grant before stdin. Require a canonical TTL of 1 through 60
seconds from monotonic startup. Expire at equality. Reject clock failure
or overflow. Expiry limits this launch only. The existing signed wire has
no expiry. Neither bearer nor proof alone grants a write.

Reuse the one-shot listener, startup deadline, hard alarm, URL-only output,
non-tty stdin bearer, exact Host and single Authorization checks. Use only
ephemeral IPv4 loopback. Reserve one attempt before transport. Bad framing,
401, disconnect and denial spend it. No new service or second client.
Bind the immutable grant to the live runtimesession generation and exact
non-null principal pointer. Stop, expiry and release retire it permanently.

## Closed request

Accept only this fixed document with exactly these five String variables.
Use the literal document below without the trailing newline.

```graphql
mutation Work($operation:String!,$expected:String!,$revision:String!,$request:String!,$signature:String!){workHandover(operation:$operation,expected:$expected,revision:$revision,request:$request,signature:$signature){storeVersion revision generation attempt phase entry}}
```

Require only query and variables in a bounded JSON object. Reject duplicate
decoded keys at every level before map conversion. Require exact decoded
document bytes. This excludes aliases, fragments, directives, defaults,
extra operations, duplicate selections and unknown arguments even when
the engine could merge or skip them. Deny every query including any schema
placeholder. Never mount this resolver on the read path.

Use pinned odin-graphql `execute_single_json` with the runtime limits,
one root, 32 KiB body, 8 KiB document and 64 KiB response. Require successful
authorization, one mutation probe and complete data. The probe only validates
typed inputs and produces maximum-width placeholder strings. Reserve and
validate both response buffers before dispatch as in workflow control.
Fill bounded slots without further allocation. Never run the document twice.

Match operation to the full launch operation and both decimal strings to
V and R. Decode bounded lowercase hex with workcli.parse_signed. Require
canonical round trip, matching action, topic, task, actor, version and
revision. Verify workboard.signature_ok and compare recomputed entry ID
to E before any directory open. Never sign, substitute newer fences or
infer rights from a supplied actor. No paths, grants, commands, prompts,
tokens or private keys in the schema. Treat signed evidence as opaque data.

## Owner and invariant

For one generation require
`success replies <= confirmed edits <= apply calls <= dispatches <= attempts <= 1`.
Count dispatch immediately before entering the store owner. Require live
identity, complete scope and proof, reserved output and an unspent attempt.
Recheck time and generation before open and before handing off to apply.
Expiry after handoff cannot undo publication. Suppress late success.
Settle once even on interruption. Never restore a spent right.

* Put the pure admission and settlement decisions in `odin/workcontrol`.
  Keep IO, GraphQL, store and CLI imports out. Use these decisions in the
  host and replay. Keep schema, transport and reservation in focused
  `odin/cmd/noko` files. Branch in work_serve_main without a new main route.
* Share a narrow typed signed path in `odin/workcli`. Keep private helpers
  private. Reuse static admission, private no-follow opens, snapshot,
  workplan facts and decision. Permit only the matching Signed_Dispatch.
  Call store.handover_apply once with original expectations. Preserve
  direct CLI behavior. Never invoke generic apply or parse CLI output.
* The store remains authoritative under the writer lock. Recheck signature,
  directory identity, nonce, board and task fences, content, chain, role,
  generation, attempt and evidence. Preserve first enrollment and publication
  rules. An accepted edit appends one signed record and increments V and R
  once without wrap. Preserve unrelated rows and history.

| Action | Required actor and state | Confirmed phase |
| --- | --- | --- |
| assign | Initial owner on unmanaged Todo with distinct keys | active |
| deliver | Current worker on active attempt | pending |
| reject | Designated reviewer on pending delivery with finding | returned |
| retry | Responsible worker on exact returned finding | active |
| supersede | Owner on active, pending or returned attempt | active |
| accept | Designated reviewer on exact pending delivery | accepted |
| reopen | Owner on exact accepted head | active |

Assign, retry, supersede and reopen start fresh attempts. Only accept
closes work. Reject all other pairs. At historical revision `a5e62e1`,
the Rust boundary tests cover spoofed principals and report limits before
effects. Composed tests include immediate cancellation. Carry forward
the refusal cases. Exclude legacy request, answer, takeover, lease report,
runtime cancellation and packet export. Exclude unsigned edits and providers.

## Confirmation and failure

Require definite apply success and a fresh validated snapshot at V + 1.
Reuse the CLI fence projection. Require the same task at R + 1 and E as
its current head. Return non-null strings matching CLI JSON store_version,
revision and fence fields in selection order. Use canonical decimal,
CLI phase spelling and lowercase entry hex. Never echo evidence or proof.

Preflight refusal means zero opens. Actual stale state requires a read.
Stale, busy, unsafe, corrupt and unauthorized refusals leave committed
state unchanged. Preserve fixed transport and engine errors. Return null
data and RESOLVER for owner failure or missing confirmation. A newer
snapshot, failed reopen, indeterminate publication or lost reply may hide
a commit. Never retry or claim rollback. Inspect with a fresh CLI
handover-show before granting again. Keep existing process exit semantics.

Keep launch storage stable through transport. Own decoded wire through
apply and confirmation. Payload and finding borrow it synchronously.
Copy only scalar results before releasing snapshots. Check every allocation.
Release wire, snapshots, descriptors and unused responses on all orderly
paths with their original allocators. Transfer one response to transport.
Wipe bearer storage. Keep diagnostics fixed and free of request data.

## Acceptance plan

Add `verify:graphql-work-control` to mise.toml and the test aggregate.
Follow `verify:graphql-work` prerequisites and Raven runner conventions.
Keep the read gate intact. Fail on missing pins, unsupported host, skipped
cases, wrong counts, incomplete logs or unexpected exits.

1. Prove in standalone pinned Lean by induction over arbitrary event lists
   that dispatch consumes a live fully matched grant at most once and
   success implies that dispatch and exact confirmation in that generation.
   Model terminal retirement and mismatches explicitly. Run the theorem
   without admits or new axioms. Require negative controls dropping revision
   equality and spend to fail. This proves decision logic only.
2. Check independent Quint transitions with deterministic witnesses for
   success, each mismatched binding, invalid proof, expiry at the boundary,
   stale generation, repeat dispatch, retirement, owner refusal and lost
   confirmation. Record init and each event with all inputs. Replay through
   public production decisions from a separate Odin consumer. Compare every
   observable after each step. Require compiled mutants ignoring signature,
   revision, expiry, spend or confirmation to diverge on named witnesses.
3. Check direct imports and pinned deps.py source lists. Require host
   imports of workcontrol, workcli, runtimesession and pinned GraphQL.
   Forbid host and vendor in workcli and all adapter dependencies in
   workcontrol. Compile external API consumers and reject private access.
   Run checked-memory native tests in both modes. Inject allocation,
   clock, open, publication and confirmation faults. Count actual probes,
   opens, applies and settlements. Assert cleanup and no partial success.
4. Exercise real debug and `-o:speed` noko binaries over loopback. Create
   synthetic tasks via CLI. Sign offline using fixture keys and CLI inspection.
   Run assign, deliver, reject, retry, deliver, accept and reopen. Exercise
   supersession and retired proofs. Compare every reply with reopened CLI
   history, revision, phase, status and board version. Interleave CLI writes
   with GraphQL and check unrelated tasks. Race equal versions for one winner.
5. Test missing consent, bad bearer and Host, read/write crossover, aliases,
   duplicates including escaped keys, fragments, extra arguments, oversized
   bodies, altered proof, valid alternate proof, actor spoof and every scope
   mismatch. Assert zero preflight opens with native counters. Check stale
   board after another topic changes, stale task, wrong role, copied store,
   damaged evidence, post-commit snapshot race and disconnect. Reopen to
   distinguish refusal from lost confirmation. Check redaction and no retry.

Use only isolated synthetic fixtures. Resolve the build root with
`python3 -B scripts/odin_paths.py` before changing HOME. Create a private
`mktemp -d "$root/run.XXXXXXXX"` for HOME, TMPDIR, TMP and TEMP. Clean
only that run. Separate build outputs, traces and logs under the assigned
.raven run. Keep minimized deterministic regressions under tests. No live
services, user data, UI, dependency changes or shared cleanup.

## Implementation notes

The code follows the reviewed design. No check has been run by the author.
Verification owns every claim below.

* `odin/workcontrol` holds the pure grant decisions, the fixed slot filling
  and the closed envelope scan. The scan checks the decoded document and the
  exact variable set before the engine runs. It only narrows what the engine
  accepts.
* `odin/workcli/signed.odin` decodes, compares and verifies one signed request
  without IO. `signed_darwin.odin` applies it once and confirms it from a fresh
  snapshot at V + 1, R + 1 and head E.
* `odin/cmd/noko/work_control_serve_darwin.odin` parses the launch form. The
  branch lives in `work_serve_main` on a `--write-once` token. The schema,
  probe, reservation and dispatch live in `work_control_server_darwin.odin`.
* The grant attempt is reserved when an authenticated request enters the
  executor, so malformed bodies spend it too.
* Native tests count owner entries with a fake owner. They show zero owner
  calls for every preflight refusal. They do not count real directory opens.
  Real opens, stale boards, copied stores, damaged evidence and disconnects are
  covered only by the loopback process checks.
* Native fault injection covers transport allocations, the clock and the owner
  status. Faults inside the store open and publication are not injected. The
  fake owner reports refused and indeterminate results instead.
* The Lean proof covers decision logic over event lists. Its negative controls
  drop the revision equality and the spend check.
* `verify:graphql-work-control` is wired into the test aggregate.

Verification owns `git diff --check HEAD` and
`mise run --jobs 1 verify:graphql-work-control ::: verify:graphql-work`.
Record final exits and complete log paths. The coordinator runs
`mise run test` on integrated sources. Leave acceptance open until review
and evidence are complete.
