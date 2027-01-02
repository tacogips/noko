# R3-F3 durable sliding window

First design only. Implementation waits for explicit approval by read-only
design review. Verification and independent final review remain open.
This extends [standalone fanout](noko-fanout-window.md) to one local
session under the existing Darwin runstore owner.

## Admission and pinning

After `noko workflow` admit exactly these new forms.

    run --store ROOT --run-id ID --durable-window [OPTIONS] [GRANT] FILE
    resume --store ROOT --run-id ID --durable-window [GRANT]

Consume the flag once in that position only. Reuse canonical IDs, run
limits, deadline, suffix parser and the complete single Claude grant with
explicit launch authorization. Require matching fresh authority for agent
execution and no grant for pure plans. Keep grant-free safety recovery
without starts. Resume accepts no file or overrides. Reuse unflagged
status and cancel by ID, including the live cancel request path. They
never launch. Preserve existing reports, exits and redaction. Reject
wrong mode before mutation, including unflagged execution of a window.
Enforce the same rules for typed requests.

Start with one entry source, one tagged worker and one terminal join.
Require exactly these three steps and the checked fanout and return roles.
Allow literal, pass, fail and admitted agent nodes with supported local
projection. Use plan defaults only. Reject unsupported bindings, recovery
edges, additional routes, batch mixing, review, waits, continue, family,
remote, model switching, profiles, Git effects, catalog and service
execution. Reject unsupported combinations before creation or dispatch.
Keep ordinary file and legacy grammar, standalone behavior, discovery,
claims and default durable refusal unchanged.

* Runhost snapshots once. Use `planhost.open_checked` on `noko-plan-1`
  with actual local capabilities. Keep every compiler and preflight check,
  including the 1 MiB ceiling, 0 through 254 operands, capacity 1 or 2
  even for empty and 4096 bytes per item. Check the tag even for zero.
* In `flowplan/local` expose a checked owner over the existing private
  view and paired window table. Validate pairing, steps, roles, spans,
  count and capacity before use. Give runstate a read-only typed projection
  in flowrun with checked item access. Never populate fixed `Edge.items`,
  infer mode from count, truncate, cast a plan or call a whole-run driver.
  Share prompt projection and deterministic node evaluation per ticket.
* Stage exact source under the existing host directory. Keep its digest
  as definition. Add a distinct versioned window binding. Commit mode,
  compiler revision and instance digests, effective limits, boot and clock
  policy and existing grant fingerprint through journal policy identity.
  Store no grant paths or consent. Reopen from pinned bytes only. Check
  identity, binding, source digest, compilation, projection and policy
  before executable rebuild. Separate structural inspection from execution.
  Recheck supplied grants before recovery writes and again before launch.
  No missing, corrupt or mismatched pin permits fallback to FILE.

## One committed cursor

Use separate `window*.odin` files in each owner. Limit shared hooks to
mode selection, validation, existing commit and effect boundaries. Keep
flowplan independent of flowrun, runstate independent of IO and runstore,
and concrete host composition outside both. No new dependency or gitlink.

Runstore owns a distinct window image version in the same journal and
selection protocol. Bind the version into integrity checks and require
agreement with the host binding. Reuse fixed record fields and event tags.
Only this version permits fanout N from 0 through 254 and C independent
of N in 1 through 2. Check worker indices below 254 structurally and
below pinned N on replay. Check every key including terminal and receipt
keys. Distinguish the join by step and claimed ticket even though it has
wave set and item zero. Preserve all old codec bounds, bytes and readers.
Reject unknown tags, mixed versions, noncanonical fields and trailing data.

Runstate owns checked create, prepare and replay for this mode. Pair each
head and scratch workspace with its own window cache. Keep legacy size
assertions. The committed cursor is the fold of the selected prefix.
Source Complete pins the route and opens `window_open` with source serial
as wave ID. Reserve records each issued key. Dispatch records its phase.
Complete records the exact receipt and output reference. Recover records
replacement attempts. Reconstruct next, slot assignments, committed indices,
escaped size, credits and join claim from those records alone. Never persist
pointers, process rights or a second progress file.

Apply the same transition in live proposal, append validation and full
rebuild. Require owner token, exact identity, stamp, revision and digest.
Recompute the whole record against the immutable plan and compare before
acceptance. Stage successful agent bytes by key and reference before append.
Validate size, hash and EOF on read. Recompute pure outputs. Orphan blobs
confer no success. Swap only on acknowledged publication and publish the
normal confirmed head receipt before effects. On uncertain commit or
receipt error stop driving, drain and reopen through normal validation
and guarded receipt repair. Never overwrite conflicting evidence.

## Transition contract

1. Preserve identity, terminal, stale command and exhaustion fences.
   Use `decide_priority` at each boundary. Cancellation precedes clock
   loss, regression or deadline, then stall by lowest serial, then recovery
   ambiguity, then normal work. Sample before refill, dispatch, start,
   completion and join. Follow the committed event even if it replaced
   the requested event.
2. Before source Reserve use `window_room` with the minimum of max steps,
   maxIssues and 256. Require N + 2 available or commit Step_Limit with
   zero starts. Debit once per reserved serial, including source and join.
   No debit on dispatch, replay or replacement. Check arithmetic before
   subtraction, increment, allocation and narrowing.
3. Use `window_issue` only into a free slot. Issued indices are exactly
   [0,next). They partition into committed, live and dropped with sum
   next at most N. Live includes reserved and dispatched and never exceeds
   C. Dropped is zero while running. Each index has one ticket and at most
   one current attempt. Refill after any committed success without waiting
   for siblings. Prefer lower indices among simultaneously ready replies.
4. Commit Dispatch for every source, worker and join. Apply `window_start`
   to worker dispatch in the fold as logical consumption only. Only a
   fresh confirmed Dispatch in this acquisition can mint a volatile right.
   Use runhost `consume_start` once against current owner, stamp, generation,
   key, dispatch revision, grant and stop sample. Replay mints none.
   Bind each actual job to that slot through physical join. Never issue
   standalone commands. A refused start cannot produce success.
5. Require `matches_reply` and exact active dispatched identity, wave,
   serial, step, index, attempt and slot. Acquire and reap before reuse.
   Reject stale, duplicate, forged or late returns without writes, charges
   or publication. Use `window_settle` with validated worker output and
   actual escaped length. Commit once by index. Equal values stay distinct.
   Check the full compact JSON array including punctuation against 196633
   bytes. Excess fails the wave without partial output.
6. Only full coverage while running allows `window_claim_join` in the
   join Reserve. Assemble the checked array in inactive storage by index.
   Empty gives `[]` immediately. Dispatch the real join once with those
   bytes. Only its successful settlement publishes the terminal sink.
   Preserve a consumed claim through stop and restart.
7. Recovery replaces only Reserved attempts as one fenced set via
   `replacement_wave`. Preserve serials and cursor. Any unresolved
   Dispatch freezes Ambiguous absent a higher priority stop, even before
   physical start or after child exit. Never repeat it. A committed
   completion survives without relaunch. Freeze the first terminal cause,
   retain decisive failure and prior receipts, close remaining Reserved
   as Unlaunched and Dispatched as Uncertain. Revoke rights, signal and
   join every owned job once. Drop revoked indices. No later refill or
   successful continuation. External exactly-once execution is outside
   this guarantee.

Allocate stable plan, paired caches, indexed results and job buffers with
the caller allocator before creation. Bound worker bytes by 254 times
4096 per cache. Keep borrowed views and prompts alive through drain.
Wipe and release in reverse order on every exit including partial failure.
Never alias mutable scratch into the confirmed head.

## Required evidence

* Run a pinned Lean proof over reachable committed prefixes beside
  runstate. Prove by induction that recovery preserves the partition and
  debit count and that join reservation is unique and implies all N
  distinct successes. Include zero and stop after claim. No admits, new
  axioms or ABI changes. Assume validated records and atomic selection.
  Test native arithmetic, IO and physical lifetime separately.
* Check an independent Quint model with seeded exploration and deterministic
  ITF witnesses for empty, refill, reverse settlement, crash cuts, takeover,
  stale replies, equal-time cancellation, failure and join. Record init,
  operation and all inputs. An importing consumer must replay decoded
  inputs through production prepare, recovery and right decisions. Compare
  each status, record, cursor, identities, attempts, credits, slots, starts,
  ordered refs, terminal and claim against expectations after every step.
  Require a passing baseline and specific first mismatches for batch wait,
  double charge, stale owner acceptance, start before confirmation, repeat
  after crash, completion-order publication, double join and ignored cancel.
  Runner errors do not count. Retain seeds and minimized regressions in tests.
* Drive real public create, append, close, rebuild and recover from an
  external Odin package. Race stale stamps and owners. Cut before and after
  Reserve, Dispatch, blob staging, Complete, receipt publication and join.
  Compare recovered prefixes and next decisions with uninterrupted folds.
  Test missing and swapped blobs, altered pins, malformed routes, wrong
  attempts, slot reuse, receipt conflict, failed sync and allocation sweeps
  with a tracking allocator. Check unchanged legacy images and rejection
  of index eight in old images. Run pinned dependency checks before and
  after and compiler rejection probes for private helpers.
* Drive actual debug and `-o:speed` CLI binaries with synthetic offline
  helpers. Assert exits, stdout, stderr, session IDs, status, cancellation,
  receipts, exact join inputs and sink bytes. Use bounded file barriers
  and start, exit and reap records. Hold zero until two starts after one
  settles. Require peak two and one start per index. Reverse completion
  order. Cover duplicates, escaped text, Unicode, capacities one and two,
  N of 0, 1, 9, 17 and 254, exact and one-short budgets, 255 rejection,
  item and encoded size boundaries and overflow. Require zero starts on
  admission failure. Check all excluded modes and old CLI goldens.
* Restart in another process with FILE replaced and removed. Demonstrate
  refill after committed settlement with no outstanding dispatch, ambiguity
  with a dispatched sibling, and no repeat across each issue and settlement
  cut including join. Test wrong and missing grants, changed executable,
  blocked sibling failure, deadline, stall, cancel during refill and cancel
  racing final success. Assert frozen receipts, no late output and no
  surviving fixture processes. Do not infer concurrency from sleeps.

Assume cooperating local owners, stable private paths and honored Darwin
storage barriers. No hostile replacement or power-loss assurance. Use only
isolated synthetic files, processes and any loopback fixtures. No network
services, credentials, personal workspaces, live providers or UI.

## Integration and handoff

Land the checked projection, scheduler fold, store and replay evidence
first after approval. If staged, leave enablement closed pending runhost
pinning, per-attempt driver, controls, CLI crash fixtures and full review.
Add `verify:durable-window` in mise.toml and the test aggregate. Preserve
every existing gate. Use pinned tools. Resolve the root with
`python3 -B scripts/odin_paths.py` before changing HOME. Use
`mktemp -d "$root/run.XXXXXXXX"` for isolated HOME, TMPDIR, TMP and TEMP.
Separate build and trace paths under `.raven`. Clean only owned scratch.

Verification owns these foreground commands and records final statuses
and complete log paths. Missing prerequisites or partial logs fail closed.

```sh
git diff --check HEAD
mise run --jobs 1 verify:durable-window ::: verify:fanout-window ::: verify:discovery
```

The coordinator integrates shared hooks and runs `mise run test`.

## Staged delivery status

Stage one is the runstate fold kernel only. See `odin/runstate/window.odin`.
It rebuilds a `flowrun.Window` from committed window facts and compares each
recorded ticket and slot against the recomputed decision. Its tests cover
N of 0, 1, 2, 9, 17 and 254, capacity 1 and 2, both settlement orders, every
sampled restart cut, no repeated start, forged and stale records, exact
budget and failure drain. `verify:durable-window` runs them in debug and
speed with the runstate package boundary check.

Still open and not claimed. The runstore window image version and codec.
Runhost pinning, the per-attempt driver, controls and the opt-in CLI form.
The Lean theorem, the Quint model with production replay and mutants.
The external consumer and the real debug and speed CLI crash fixtures.
Independent final review. Enablement stays closed until these land.

## Integration note: version separation from monitored runs

Another approved feature, monitored runs, already owns `NOKOHST4` on regular
HST bindings and `NOKORUN1` version 2 on runstore images. This never-deployed
window branch therefore takes its own identifiers. The approved invariants above
are unchanged; only the wire names differ.

- Binding magic is `NOKOWIN1` (`BINDING_MAGIC_WINDOW`), built by
  `build_window_binding` and read by `decode_window_binding`. The layout is the
  usual 232-byte binding and the embedded header is the ordinary version-one
  header. A window binding never decodes as a legacy or monitored binding, and
  monitored bytes never decode as a window binding.
- The runstore window image is `IMAGE_VERSION_WINDOW = u16(3)` for both header
  and frames. Version 1 stays the normal image, version 2 stays reserved for
  monitored runs and is rejected here, and every other version is unassigned and
  rejected, including after a correct integrity rehash. Mixed header and frame
  versions never verify.
- Normal image and receipt bytes stay byte for byte identical.
- Activation default. The window mode is open in every build. The staging
  switches `NOKO_DURABLE_WINDOW` and `NOKO_WINDOW_DISCOVERY` are removed. Only
  an explicit `--durable-window` directly after `--run-id` on `run` or `resume`
  selects the mode. Ordinary runs, status, cancel, continue, profile grants and
  `--allow-model` are unchanged, and the flag on any of them is a usage error.
  The registry and the rendered index always list the flag on the existing
  durable run and resume entries, with no new operation, ID or ordinal. Journal
  and binding compatibility are unchanged. Verification of this activation is
  still pending. The operator, consumer and CLI checks have not yet been run
  against the open default.
