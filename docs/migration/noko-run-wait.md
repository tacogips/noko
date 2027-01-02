# R2-F2 / RC2 durable question

First design. Implementation requires explicit approval from independent
read-only design review. This covers one local CLI continuation across
process loss. Service races, catalog start, rerun and operator reconciliation
remain open. Keep the existing runstate, runstore and runhost contracts
except for the transitions below.

## Public operation

Use the persistent local file path. As a first bounded form allow one
optional member on a serial agent fanout's `fanoutDecl`.

```json
{"items":["left","right"],"concurrency":1,
 "question":{"item":1,"prompt":"Publish result?","response":"boolean"}}
```

The zero-based item must exist. Require an integer token, a printable
ASCII prompt of 1 to 128 bytes with visible text and the exact type above.
Reject extra, missing or duplicate fields, multiple declarations, other
targets, parallel waits and unsupported types anywhere before parent
launch. Preserve the existing limits and diagnostic order. Plain run
and other unsupported executors must reject this extension. Never ignore it.

```text
noko workflow run --store ROOT --run-id ID GRANT FILE
noko workflow status --store ROOT --run-id ID
noko workflow resume --store ROOT --run-id ID
noko workflow continue --store ROOT --run-id ID --question-id Q --if-revision N --answer true GRANT
noko workflow cancel --store ROOT --run-id ID
```

GRANT denotes the existing complete matching resume grant. Accept only
one literal token `true` or `false`. Both continue. Replace the selected
item's input with those exact ASCII bytes at normal agent job preparation.
Keep its ticket, sealed operation and normal dispatch policy. Never source
input from argv after commit or reinterpret it as options. No new launcher.

On suspension return the verified run view with a `pending_question`
object containing `id`, `revision`, `key`, `prompt` and `response`.
Use JSON escaping. Omit the field otherwise. Q is the lowercase hex
encoding of the canonical store key bytes followed by the eight-byte
little-endian park revision, encoded together. This binds run, definition,
policy, serial, step, wave, item and attempt. N is that revision in
canonical positive decimal within the journal limit. Neither grants authority.
Status stays read-only. Live pending run and empty resume exit 0 with
the same question and no worker left running. Empty resume needs no
grant to redisplay. It makes no commit while the wait remains valid.

Keep help and syntax checks before store access. Malformed continue
uses usage exit 2. Preserve store, binding, rebuild and safety errors.
For continue reject absent, terminal, consumed or mismatched questions
with `stale_question` and exit 1 after a verified open. A competing owner
may instead get the existing busy error. Check launch consent before
consumption. Use existing grant errors. No rejection can advance work.
Use the runhost stderr format and normal resume result codes after
acceptance. Keep all unrelated stdout, stderr and exit codes byte stable.

## Checked transitions

For each parked key and revision the durable history must satisfy
`0 <= joins <= accepted continuation receipts <= dispatches <= consumes <= 1`.
Count successful publication for this item at its wave join. A consume
creates exactly one eligible reservation in the same successor. No
pending state has a launch right. No process can reconstruct a spent
right from history. This bounds local authorization only.

1. Compile the sealed bytes on create and reopen. Match the declaration
   against the actual incoming fanout and live ticket. After Reserve,
   require the selected key to be the sole active entry and Reserved.
   Block Dispatch even if the process dies before Park. Commit Park
   with that key. Release the owner after publication and cleanup.
   Keep prior receipts, slots, order, cursor and budget charges intact.
2. Under exclusive store ownership revalidate the head stamp, identity,
   expected revision, phase and complete key. Derive the prompt and type
   from the pinned plan. A pending takeover through store recovery returns
   Idle after safety checks. Do not rotate this attempt or append a poll.
   Continue compares Q and N against this head. Commit AnswerTrue or
   AnswerFalse on that key. This clears pending and installs the typed
   input on the same reservation. No second Reserve or budget charge.
3. After definite commit use the ordinary coordinator. On loss before
   Dispatch, granted resume recovers the unissued reservation with the
   usual fresh attempt. Carry the committed answer by original park key
   and unchanged ticket through that replacement. Reject old worker keys.
   Never ask again for that ticket. Before Park, normal recovery instead
   parks the replacement. A later wave needs its own question.
4. Only acknowledged Dispatch mints one owner-local Right. Recheck
   authority and cancellation at start and settlement. Record the real
   result through Complete and join in item order. Clear the answer on
   closure. A dispatched key without a trusted receipt on recovery stays
   uncertain even if no start was observed. Surface the existing safety
   outcome and never retry it. Replay confirmed receipts without launch.
5. Retain existing guard order, including cancellation before clock loss
   or deadline equality, then stall and recovery ambiguity. Waiting spends
   elapsed time. Never reset the boot fence, counters or exhaustion rules.
   A winning stop invalidates pending and eligible work. A revoked owner
   cannot append, launch or publish late success. A stop after consumption
   cannot restore the question. Drain and join any started workers.

## Ownership and persistence

* Keep routing in `odin/cmd/noko/main.odin` minimal. Put continue parsing,
  display and coordination in named wait files in `odin/runhost`. Reuse
  the grant parser, session, recovery, advance and worker paths. Keep
  model and profile behavior intact. Use the same durable compile path
  for every reader of these histories.
* Extend the actual `flowrun.plan_compile` schema path with a durable
  entry and bounded plan metadata. Keep standalone admission closed.
  Put pure decisions in `odin/runstate/wait.odin`. Enforce them in
  prepare and rebuild, including denial of direct dispatch or fabricated
  answer events. Keep wait state in Workspace derived from the journal.
* In `odin/runstore` extend the fixed record codec with explicit tags
  Park 7, AnswerTrue 8 and AnswerFalse 9. Keep 0 through 6 and old
  bytes unchanged. Use the existing event key and zero unused fields.
  Check tag bounds, canonical encoding, structural inspection and full
  semantic replay. Reject impossible histories even with valid checksums.
  No side file, new database or independent answer cache.
* Use prepare on scratch and existing conditional append. Install only
  the acknowledged successor. On definite failure retain the old head.
  On unresolved persistence report both candidate stamps and stop.
  Resolve under the existing lock on reopen before deciding anything.
  Never hold a write transaction across a worker call.
* Borrow argv only during parsing and execution. Copy plan data into
  owned bounded storage. Retain job input through physical join. Release
  scratch, plan, slots and handles on every exit. Check arithmetic,
  existing size assertions and allocation failure at each owner.

## Acceptance and independent evidence

Run linked debug and `-o:speed` Noko binaries as separate processes.
Use ordinary public commands and a counted local fixture executable
for success. Reserve instrumented barriers for fault injection. Use
synthetic grants, workdirs, homes and stores only. No user data, live
providers, credentials, UI, network or services.

* Extend the serial fanout regression in `odin/runhost/tests/model_check.py`
  with a separate wait suite. Accept left once. Park right. Edit or remove
  FILE, reopen twice and compare Q, N, receipt bytes and launch counts.
  Race identical and opposite answers from two processes. Require one
  winner, one answer event, one matching Dispatch and one right start.
  Check the exact fixture input for both Boolean values in separate runs,
  distinct returned outputs, ordered joined bytes and one terminal result.
  Retry continue after completion. Require zero additional effects.
* Cover malformed and boundary declarations even on untaken paths,
  invalid answer case, duplicate options, overflow, wrong run, changed
  binding, missing grant, superseded wave, stale revision, takeover,
  cancel before and after answer, revoked launch and late receipt.
  Inspect actual journal deltas and both output streams. Check old store
  goldens, corrupt tags, direct API bypasses and unchanged legacy errors.
* Kill and reap before and after Park, answer, Dispatch and Complete
  commits, after physical start and after result sync. Reopen each time.
  Require pending before answer, resumable input after answer, no new
  start after ambiguous dispatch and no repeated confirmed work. Inject
  short writes, disk full, access loss, sync and rename failures and lost
  acknowledgement. Require exactly the predecessor or full successor.
  Check allocator tracking, forced OOM, leaks and cleanup in both modes.
* Add a runnable Lean trace induction over park, guarded consume,
  takeover, dispatch, stop and replay. Prove single consumption and
  simultaneous eligibility for a fixed fence, with stale steps inert.
  Include reachable success and refusal vectors. No admits or new axioms.
  Require the proof to fail when consumption leaves pending enabled.
* Run Rust-backed Quint with deterministic witnesses and fixed seeds.
  Cover both writers, both answers, crash cuts, stale keys, ordered
  siblings, cancellation and uncertainty. Record init and each action's
  inputs. Replay through public production decisions from decoded inputs.
  Compare status, fence, answer, eligibility, rights, receipts, cursor
  and terminal after every step. Require targeted mutants that ignore
  revision, double consume, drop input or reissue Dispatch to diverge.
  Pass baseline and restored controls. Keep minimized failing ITF under
  tests. Neither proof nor replay establishes filesystem durability.
* Check public imports from an external consumer and transitive package
  exclusions with `verify:packages`. Keep runstate and decision replay
  free of runstore, host, process drivers and UI. Keep codecs private.

## Integration handoff

After approval land schema and decisions, codec and reopen, then host
and binary coverage. Coordinate shared enum switches, CLI dispatch and
mise entries with adjacent lanes. Keep dependency pins and prior gates.
Add `verify:run-wait` and its checks to `mise.toml` and the test aggregate.
Fail closed on missing pinned tools, witnesses, fixtures or incomplete logs.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for private scratch and set TMPDIR,
TMP and TEMP there. Separate builds, traces and logs under `.raven`.
Clean only this invocation's scratch. The verification node owns one
foreground run of each command below.

```sh
git diff --check HEAD
mise run --jobs 1 verify:run-wait ::: test:runstate ::: test:runstore ::: test:runhost
```

Record source and dependency revisions, final exits, complete log paths,
seeds, winning key, event order, launch counts and effect certainty.
The coordinator runs `mise run test` on integrated sources. Independent
final review and downstream service acceptance remain separate gates.
