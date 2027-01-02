# Local child reservations and family inspection

First design for runtime R3-F3 and R2-F2. Approval is pending. Independent
design review must explicitly approve this contract before implementation.
Any changed invariant or proof assumption returns to review.

## Executable slice

Add these Darwin commands. Use the existing ID, private root, limit and
deadline parsers. Reject extra options and operands before opening storage.

    noko workflow run-child --store ROOT --run-id N [--max-steps K] [--deadline-ms D] PARENT CHILD
    noko workflow resume-child --store ROOT --run-id N
    noko workflow cancel-child --store ROOT --run-id N
    noko session family N --store ROOT [--output json]

The first command explicitly binds the parent's second step to a call.
Compile two exact bounded `noko-local-v1` snapshots once before creation.
Require different workflow IDs. Accept only a straight parent literal,
pass, pass and a child pass followed by literal, pass or fail. Require
distinct step uses, unconditional local edges and a final sink. Reject
extra nodes, branches, cycles, agents and further calls before any write.
The special pass invokes the child only in this versioned operation.
Ordinary pass semantics stay fixed. Depth is one and there is one call.

Parent initial input is explicitly empty. Pin the exact nonempty literal
bytes as the projected child input. Require the first parent result to
match them. Seed the child entry pass with that input. Return the child's
actual sink bytes to the parent call and route those bytes through the
last pass. A different child literal must change the parent sink. A failed
child fails the call and prevents the last step. No CLI accepts a result,
replacement source, new budget or new deadline on reopen.

## Authority and representation

Keep one selected parent journal and one exclusive runstore cursor.
Embed the child history in that journal. A child ID is the pair of root
ID and call ordinal one. It has no independent store path or claim.
Use a distinct child policy domain for scheduler identity even when
sharing the numeric run ID. Reject any standalone access as a child.

* `odin/runstate` owns a bounded family workspace and pure prepare and
  replay operations in separate files. Reuse the production flowrun
  scheduler for each member, existing ticket checks, routing and result
  references. Add explicit input seeding and call settlement only here.
  Keep the waiting ticket live. Never run a second self-driving loop.
* `odin/runstore` owns versioned create, rebuild, append and committed
  read operations. Use the same root ID namespace, lock, sealed owner,
  stamp, selected file, barriers and publication recovery as version one.
  Add distinct magic and version to the checked header, records and
  receipt binding. Keep existing codecs, public layouts and ABI intact.
  Reject unknown versions without fallback. Never reinterpret a family
  as a singleton or let an old writer replace it.
* `odin/runhost` owns admission, immutable host files, receipt publication,
  serial coordination, join and read projection. Extend `odin/cmd/noko`
  dispatch and `odin/operator` discovery, help, examples and independent
  expectations together. Keep operator independent of execution imports.
  No new driver, database, catalog, service or vendor dependency.

Bind the header to the pinned store directory device and inode, root ID,
both definition lengths and SHA-256 digests, input lengths and digests,
call mapping, policy version, root limit, boot, start and deadline.
Use domain-separated policy digests covering these pins. Keep exact
source and input bytes in private immutable host storage. Staging the
parent bundle creates no child session. Recheck lengths, hashes, admission
and projection on rebuild. Never reread authoring paths. Keep raw bytes
out of the journal and inspection. Preserve private local storage and
trusted coordinator assumptions. Checksums cannot detect whole-store
rollback or authenticate a hostile writer.

Use canonical fixed-width tags and fields, checked lengths, zero unused
fields and chained predecessor digests. Reject overflow, trailing data,
gaps and impossible transitions. Cap the whole history at 4096 revisions
including a reserved final stop. Each append compares the live owner,
cursor, root identity, selected revision and digest. Recompute the exact
successor from the checked head and command in scratch. Commit one record
by the existing synchronized replacement protocol. Swap only on definite
acknowledgement. Rejection changes no head or launch right. Unknown
publication invalidates the cursor. Reopen and validate the selected
prefix before deciding anything else. Never infer absence from an error.

## Checked transition contract

The reservation key contains both pinned identities and input references,
the child ID, full parent ticket including wave and item, parent attempt
and reservation revision. Record member keys, root charge, time, phase,
result reference and successor evidence on each applicable transition.
Owner tokens and one-use launch rights stay process local.

1. Run the parent seed normally. On issue of the call, commit the exact
   parent reservation and park the ticket. This is the first durable
   link. No child initialization, job, output or call effect may precede
   its acknowledgement. A failed claim or invalid reservation starts zero
   children. The parked call is a coordinator wait with no worker slot.
2. Under a current claim, check the selected reservation again. If the
   child is absent, append Start once with its initial scheduler and
   pinned input. A matching child resumes its recorded cursor. A different
   key, root, image, attempt or input is a conflict. Never overwrite it.
   A child without the earlier reservation is corrupt. Start is a durable
   scheduler transition and grants no worker permission.
3. Run child jobs through Reserve, acknowledged Dispatch, one-use start,
   physical join and Complete. Match the full member key, owner, slot
   generation and dispatch revision. Keep the terminal child receipt
   and immutable output reference in the selected history. Validate exact
   output bytes before use. Reopen after settlement consumes that receipt
   without executing the child again.
4. Publish once from the matching settled child and still waiting call.
   Commit consumption, parent ticket disposition, result, route and next
   cursor or failure together. Reject a second publication even with
   identical bytes. A recovered consumed call continues at the committed
   successor. It cannot issue Start or publish again.

After interruption acquire a fresh owner and rebuild both members before
work. The durable wait survives takeover unchanged. Revoke all old rights.
Apply existing recovery to ordinary reservations with fresh charged
attempts. An orphaned dispatched job without confirmed settlement freezes
the family as ambiguous. Never redispatch it. Distinguish this cut from
Start before job issue, which can safely continue. A failed receipt write
after journal commit blocks inspection until the owning recovery path
republishes from validated history. Never redo a committed operation.

Use one checked root counter in 1..256 for the limit. Debit one per
ordinary job attempt, one for the parent call reservation and one for
child Start. Charge replacements before issue. Matching recovery and
receipt consumption cost zero. Never refund or reset. The successful
example needs six units. Insufficient credit commits Step_Limit before
new work. Already paid work may settle. Keep member scheduler bounds too.
Use one shared physical slot. Retain jobs, buffers and cancellation context
through physical join even on stop or owner loss. Never wait for a child
while holding that slot. Borrow argv only during parsing. The session
owns copied snapshots and stable workspaces from its allocator. Unwind
partial acquisition in reverse order and release once after drain.

Sample the original root clock and cancellation at every transition and
immediately before actual start. Preserve runstate guard precedence.
Clock discontinuity fails closed. Use the original absolute expiry for
both members. Serialize cancel under the same owner fence. Report busy
on contention without claiming cancellation. A committed root stop
revokes both members, preserves settled evidence and freezes the entire
prefix. No later success, delivery or continuation is legal, including
after restart. A late worker can only drain. Terminal replay is read-only.

## Confirmed family view

Follow `runhost.session_read` and `runstore.committed`. Select by root ID
only. Decode the pinned binding and receipt. Validate policy, selected
header, identity, revision, chain digest and terminal equality. Fold the
links from that same checked image while descriptors remain pinned.
Recheck root, host, named files, sizes and binding and receipt bytes in
the final callback before the store's last image check. Never combine
two independent reads. Do no create, repair, lock acquisition or sync.

Return one root row for a confirmed version one run. For a family return
root first and at most one child row from reservation onward. Include
root revision and digest, member ID, parent ID, definition digest, call
attempt, phase and terminal cause with explicit missing values. Distinguish
reserved without child, started, settled and consumed. Preserve a stopped
root alongside the last link phase. Use fixed field order, decimal string
IDs and counters, lowercase hex and final LF. Buffer at most 4096 bytes
before output. Invalid syntax exits 2. Missing, denied, stale, malformed,
oversized or raced reads exit 1 with no stdout. Report write failure.
Never return empty success. Preserve existing session status output.

## Acceptance and handoff

Use the historical handoff as behavioral evidence. Adapt the cycle and
depth checks at lines 518–609, pin drift at 691–739, reopen and rollback
at 815–1026, strict reads and delivered-call fences at 1081–1166 and
divergent replay at 1184–1268. Deeper chains remain outside this slice.

* Put `RunFamily.lean`, a Quint model and external replay beside runstate.
  Run Lean on a prefix induction over accepted and rejected steps. Prove
  every Start has a strictly earlier matching reservation, each key starts
  and publishes at most once, and stop excludes later success. Show the
  debit guard preserves the bound. No admits or new axioms. This proves
  logical ordering under atomic append. Native tests own durability.
* Check Quint with the pinned Rust evaluator. Export deterministic named
  witnesses for each cut, absent, same, conflict, stale claimant, duplicate,
  exhausted credit, stop before delivery and late join plus seeded traces.
  Record all action inputs. Replay through public production decisions
  from init and compare every observable after every step. Require clean
  pass, targeted rejection at the changed step and field, then pristine
  pass for mutants changing order, identity, charge, stop, slot and delivery.
  Keep minimized failing regressions under owner tests.
* Add runstore fault tests and runhost process tests. Race two claimants.
  Force process death on both sides of reservation, Start, Dispatch,
  child settlement, parent publication and receipt replacement. Use
  deterministic test barriers in the real coordinator. Reopen in a new
  process. Assert exact prefix, launch counts, charges and sink. Exercise
  old owner at unchanged revision, duplicate reply, swapped store or
  image, altered input, stale receipt, failed sync, disk full, cancelled
  wait, deadline across restart and delayed physical join.
* Drive actual debug and `-o:speed` noko binaries through discovery, help,
  sequential success, failure, limits five and six, resume and cancel.
  Compare repeated text and JSON for singleton, pending and complete
  families. Change authoring files after admission. Check denied reads,
  final-name swaps, missing evidence and unchanged directory contents.
  Track leaks, allocation failures and double release. Exercise public
  imports from a separate consumer and reject private access. Use the
  package dependency helper to exclude runhost and runstore from state
  replay and execution dependencies from operator. Retain existing
  flowrun transitive imports and all version one checks.

Add `verify:run-family` to `mise.toml` and the test aggregate. Include
the proof, model, mutation controls, package checks and real CLI discovery
cases above. Use pinned mise tools and fail on missing prerequisites.
Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for synthetic fixtures and isolated
HOME, TMPDIR, TMP and TEMP. Clean only that run. Separate binaries, traces
and complete logs under .raven. Use foreground processes and reap every
fixture. No providers, credentials, user data, UI, network or services.

After approval implement state, store, host and CLI in that order.
Coordinate shared discovery and mise edits with integration. Preserve
other lanes and dependency pins. Verification owns `git diff --check HEAD`
and `mise run --jobs 1 verify:run-family ::: verify:discovery`. Record
the exact revision, final exits and complete log paths. Incomplete logs
leave acceptance open. The coordinator runs `mise run test` on integrated
sources. Independent final review follows. No checks have run at design.

## Joined operations

This contract composes with the other shipped Darwin operations. None of
them changes the grammar, bytes or exits of another.

* Durable wait: [noko-run-wait.md](noko-run-wait.md). The boolean
  `question` member of a serial agent fanout is accepted only by
  `plan_compile_durable`. The seeded child plan from
  `plan_compile_seeded` rejects it as an unknown key, and the durable
  compiler never seeds a pass entry. Both are named internal compile
  modes of one closed parser. `plan_compile` keeps the ordinary grammar.
* Session diff and receipt: [noko-session-diff.md](noko-session-diff.md).
  `noko session status`, `events`, `result` and `diff` keep their syntax.
  `noko session family` is a separate read-only form with its own entry.
  Dispatch routes `family` and `diff` inside `noko session` before the
  status parser.
* Git finalization: [noko-git-finalize.md](noko-git-finalize.md). The two
  Git forms keep ordinals 76 and 77 and never touch a child journal.
* Standalone fanout windows: [noko-fanout-window.md](noko-fanout-window.md).
  The `window` declaration is a closed `noko-plan-1` form for standalone
  runs. Child reservations take only the straight local plans above.

Discovery keeps every earlier ordinal. The four child entries are
appended last: `noko.workflow.run-child` 78, `noko.workflow.resume-child`
79, `noko.workflow.cancel-child` 80 and `noko.session.family` 81. The
index has 82 entries and every consumer (operator tests, check.py and the
external consumer) pins those counts.
